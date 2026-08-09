#!/usr/bin/env bash
set -euo pipefail

# One-shot bootstrap for the concrete OpenBao reference LXC. It records the
# successful manual deployment path; it is not a repair or upgrade tool.

readonly VMID=102
readonly HOSTNAME=openbao
readonly ADDRESS=10.10.30.10/16
readonly GATEWAY=10.10.0.1
readonly NAMESERVER=10.10.0.1
readonly TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst
readonly STORAGE=local-lvm
readonly BRIDGE=vmbr0
readonly POSTGRESQL_VMID=101
readonly DATABASE_SECRET=/secrets/database-service/allocations/openbao/application-password
readonly GUEST_BOOTSTRAP=/run/openbao-bootstrap
readonly OPENBAO_ARCHIVE=openbao_2.6.1_linux_amd64.tar.gz
readonly OPENBAO_RELEASE=https://github.com/openbao/openbao/releases/download/v2.6.1

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_root() {
  [[ ${EUID} -eq 0 ]] || die "run as root"
}

preflight_repository() {
  local repo_root

  repo_root=$(git rev-parse --show-toplevel)
  [[ -z $(git -C "$repo_root" status --short) ]] || die "repository is not clean"
  [[ $(git -C "$repo_root" rev-parse HEAD) == $(git -C "$repo_root" rev-parse origin/main) ]] ||
    die "HEAD does not match origin/main"
}

preflight_postgresql() {
  [[ $(pct status "$POSTGRESQL_VMID") == 'status: running' ]] || die "PostgreSQL LXC is not running"
  pct config "$POSTGRESQL_VMID" | grep -Fxq 'hostname: postgresql-main'
  pct exec "$POSTGRESQL_VMID" -- ip -4 -o address show dev eth0 scope global | grep -Fq '10.10.20.10/16'
  # The single quotes intentionally pass dpkg-query's field expression literally.
  # shellcheck disable=SC2016
  [[ $(pct exec "$POSTGRESQL_VMID" -- dpkg-query -W -f='${Version}' postgresql-18) == 18.4-0ubuntu0.26.04.1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- pg_isready -q
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc \
    "SELECT count(*) FROM pg_database WHERE datname='openbao';") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc \
    "SELECT count(*) FROM pg_roles WHERE rolname='openbao' AND rolcanlogin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc \
    "SELECT count(*) FROM pg_roles WHERE rolname='openbao_owner' AND NOT rolcanlogin;") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc \
    "SELECT count(*) FROM pg_auth_members m JOIN pg_roles member ON member.oid=m.member JOIN pg_roles parent ON parent.oid=m.roleid WHERE member.rolname='openbao' AND parent.rolname='openbao_owner';") == 1 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc \
    "SELECT r.rolname FROM pg_database d JOIN pg_roles r ON r.oid=d.datdba WHERE d.datname='openbao';") == openbao_owner ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW ssl;') == on ]] ||
    die "PostgreSQL SSL is not enabled"

  [[ -f $DATABASE_SECRET && ! -L $DATABASE_SECRET ]] || die "database secret is missing or unsafe"
  [[ $(stat -Lc '%U:%G %a' "$DATABASE_SECRET") == 'root:root 600' ]] || die "unsafe database secret metadata"
  [[ -s $DATABASE_SECRET ]] || die "database secret is empty"
  [[ ! -e /secrets/openbao && ! -L /secrets/openbao ]] || die "OpenBao bootstrap secrets path already exists"
}

preflight_target() {
  local available_kib template_path

  ! pct status "$VMID" >/dev/null 2>&1 || die "VMID $VMID already exists"
  [[ ! -e /etc/pve/lxc/102.conf ]] || die "LXC configuration already exists"
  ! pct list | awk 'NR > 1 {print $3}' | grep -Fxq "$HOSTNAME" || die "hostname already exists"
  ! qm list | awk 'NR > 1 {print $2}' | grep -Fxq "$HOSTNAME" || die "VM hostname already exists"
  ! lvs --noheadings -o lv_name | tr -d ' ' | grep -Eq '^vm-102-' || die "VMID storage volume exists"
  [[ ! -e /var/lib/lxc/102 ]] || die "LXC filesystem path already exists"

  pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" && $3 == "active" {found=1} END {exit !found}' ||
    die "$STORAGE is not active"
  available_kib=$(pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" {print $6}')
  [[ $available_kib =~ ^[0-9]+$ ]] || die "cannot determine free storage"
  (( available_kib >= 20 * 1024 * 1024 )) || die "less than 20 GiB available"
  ip link show dev "$BRIDGE" >/dev/null 2>&1 || die "$BRIDGE is missing"
  template_path=$(pvesm path "$TEMPLATE")
  [[ -f $template_path ]] || die "Ubuntu 26.04 template is missing"

  ! grep -RqsF '10.10.30.10' /etc/pve/lxc /etc/pve/qemu-server || die "target address appears in a guest configuration"
  ! ip -4 address show | grep -Fq '10.10.30.10/' || die "target address is assigned to the host"
  ! ip neigh show | awk '$1 == "10.10.30.10" && $NF !~ /FAILED|INCOMPLETE/ {found=1} END {exit !found}' ||
    die "active neighbor entry conflicts with target address"
  if command -v arping >/dev/null 2>&1; then
    arping -D -c 3 -w 3 -I "$BRIDGE" 10.10.30.10 >/dev/null 2>&1 || die "duplicate address detected"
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
      --swap 0 \
      --rootfs "$STORAGE:20" \
      --net0 "name=eth0,bridge=$BRIDGE,ip=$ADDRESS,gw=$GATEWAY,type=veth,firewall=1" \
      --nameserver "$NAMESERVER" \
      --onboot 1 \
      --start 0
  )

  [[ $(pct status "$VMID") == 'status: stopped' ]]
  pct config "$VMID" | grep -Fxq 'arch: amd64'
  pct config "$VMID" | grep -Fxq 'cores: 2'
  pct config "$VMID" | grep -Fxq 'features: nesting=1'
  pct config "$VMID" | grep -Fxq 'hostname: openbao'
  pct config "$VMID" | grep -Fxq 'memory: 4096'
  pct config "$VMID" | grep -Fxq 'nameserver: 10.10.0.1'
  pct config "$VMID" | grep -Fxq 'onboot: 1'
  pct config "$VMID" | grep -Fxq 'rootfs: local-lvm:vm-102-disk-0,size=20G'
  pct config "$VMID" | grep -Fxq 'swap: 0'
  pct config "$VMID" | grep -Fxq 'unprivileged: 1'
  pct config "$VMID" | grep -Eq '^net0: name=eth0,bridge=vmbr0,firewall=1,gw=10\.10\.0\.1,hwaddr=[^,]+,ip=10\.10\.30\.10/16,type=veth$'
  [[ -z $(pct pending "$VMID" | sed -n '2,$p') ]] || die "new LXC has pending changes"
}

start_and_check_guest() {
  local attempt=0 state ipv4 route ready=0

  pct start "$VMID"
  while (( attempt < 60 )); do
    attempt=$((attempt + 1))
    state=$(pct exec "$VMID" -- systemctl is-system-running 2>/dev/null || true)
    ipv4=$(pct exec "$VMID" -- ip -o -4 address show dev eth0 scope global 2>/dev/null || true)
    route=$(pct exec "$VMID" -- ip -4 route show default 2>/dev/null || true)
    if [[ $state == running && $ipv4 == *'10.10.30.10/16'* && $route == *'default via 10.10.0.1 '* ]]; then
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

allow_openbao_database_client() {
  pct exec "$POSTGRESQL_VMID" -- python3 - <<'PY'
import os
import pathlib
import stat

path = pathlib.Path("/etc/postgresql/18/main/pg_hba.conf")
rule = "hostssl openbao openbao 10.10.30.10/32 scram-sha-256"
text = path.read_text(encoding="utf-8")
active = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]
if rule in active:
    raise RuntimeError("OpenBao HBA rule already exists")
for line in active:
    fields = line.split()
    if fields[0].startswith("host") and fields[3] not in {"127.0.0.1/32", "::1/128"}:
        raise RuntimeError("unexpected existing remote HBA rule")
st = path.stat()
temporary = path.with_name(".pg_hba.conf.ralf-openbao.tmp")
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, stat.S_IMODE(st.st_mode))
try:
    os.fchown(fd, st.st_uid, st.st_gid)
    payload = (text.rstrip("\n") + "\n" + rule + "\n").encode("utf-8")
    written = 0
    while written < len(payload):
        written += os.write(fd, payload[written:])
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

  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW listen_addresses;') == localhost ]]
  pct exec "$POSTGRESQL_VMID" -- pg_conftool 18 main set listen_addresses 'localhost,10.10.20.10'
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc \
    "SELECT count(*) FILTER (WHERE error IS NOT NULL)||'|'||count(*) FILTER (WHERE type='hostssl' AND database=ARRAY['openbao'] AND user_name=ARRAY['openbao'] AND address='10.10.30.10' AND netmask='255.255.255.255' AND auth_method='scram-sha-256') FROM pg_hba_file_rules;") == '0|1' ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- awk '/^[[:space:]]*host/{count++} END{print count}' /etc/postgresql/18/main/pg_hba.conf) == 5 ]]

  pct exec "$POSTGRESQL_VMID" -- systemctl restart postgresql.service
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- pg_isready -q
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW listen_addresses;') == 'localhost,10.10.20.10' ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW ssl;') == on ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc 'SHOW password_encryption;') == scram-sha-256 ]]
  ! pct exec "$POSTGRESQL_VMID" -- ss -ltn | awk '$4 ~ /:5432$/ {print $4}' | grep -Fxq '0.0.0.0:5432'
}

install_guest_dependencies() {
  if pct exec "$VMID" -- sh -c \
    'grep -RilE "apt\.postgresql\.org|postgresql\.org/pub/repos/apt|PGDG" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null'; then
    die "PGDG source is present"
  fi
  pct exec "$VMID" -- apt-get update
  pct exec "$VMID" -- env DEBIAN_FRONTEND=noninteractive \
    apt-get -y --no-install-recommends install ca-certificates curl postgresql-client-18
}

stage_database_secret() {
  pct exec "$VMID" -- install -d -o root -g root -m 0700 "$GUEST_BOOTSTRAP"
  pct push "$VMID" "$DATABASE_SECRET" "$GUEST_BOOTSTRAP/database-password" --perms 0600
  pct exec "$VMID" -- chown root:root "$GUEST_BOOTSTRAP/database-password"
}

test_database_and_write_runtime_credential() {
  pct exec "$VMID" -- python3 - <<'PY'
import os
import pathlib
import stat
import subprocess
import urllib.parse

bundle = pathlib.Path("/run/openbao-bootstrap")
secret_path = bundle / "database-password"
pgpass = bundle / "database.pgpass"
password = secret_path.read_text(encoding="ascii")
if not password or any(ord(character) < 33 or ord(character) > 126 for character in password):
    raise RuntimeError("invalid database secret")
try:
    pgpass.write_text(f"10.10.20.10:5432:openbao:openbao:{password}\n", encoding="ascii")
    os.chmod(pgpass, 0o600)
    result = subprocess.run(
        ["psql", "-X", "--no-psqlrc", "--host", "10.10.20.10", "--username", "openbao", "--dbname", "openbao", "--tuples-only", "--no-align", "--command", "SELECT current_database(),current_user,(SELECT ssl FROM pg_stat_ssl WHERE pid=pg_backend_pid());"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env={"PATH": "/usr/bin:/bin", "PGPASSFILE": str(pgpass), "PGSSLMODE": "require", "PGCONNECT_TIMEOUT": "10"},
    )
    if result.returncode or result.stdout.strip() != "openbao|openbao|t":
        raise RuntimeError("redacted PostgreSQL TLS/SCRAM validation failure")
finally:
    pgpass.unlink(missing_ok=True)

target = pathlib.Path("/etc/openbao/env")
if target.exists() or target.is_symlink():
    raise RuntimeError("OpenBao environment file already exists")
url = "postgresql://openbao:" + urllib.parse.quote(password, safe="") + "@10.10.20.10:5432/openbao?sslmode=require&application_name=openbao"
temporary = target.with_name(".env.ralf-openbao.tmp")
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
try:
    os.fchown(fd, 0, 0)
    os.fchmod(fd, 0o600)
    payload = ("BAO_PG_CONNECTION_URL=" + url + "\n").encode("utf-8")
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

install_openbao() {
  pct exec "$VMID" -- curl --fail --silent --show-error --location \
    --output "$GUEST_BOOTSTRAP/checksums.txt" "$OPENBAO_RELEASE/checksums.txt"
  pct exec "$VMID" -- curl --fail --silent --show-error --location \
    --output "$GUEST_BOOTSTRAP/$OPENBAO_ARCHIVE" "$OPENBAO_RELEASE/$OPENBAO_ARCHIVE"
  pct exec "$VMID" -- python3 - <<'PY'
import hashlib
import os
import pathlib
import tarfile

bundle = pathlib.Path("/run/openbao-bootstrap")
archive = bundle / "openbao_2.6.1_linux_amd64.tar.gz"
checksums = bundle / "checksums.txt"
expected = None
for line in checksums.read_text(encoding="utf-8").splitlines():
    fields = line.split()
    if len(fields) == 2 and fields[1].lstrip("*") == archive.name:
        expected = fields[0].lower()
        break
if expected is None or hashlib.sha256(archive.read_bytes()).hexdigest() != expected:
    raise RuntimeError("OpenBao archive checksum mismatch")
with tarfile.open(archive, "r:gz") as handle:
    members = [member for member in handle.getmembers() if member.name == "bao" and member.isfile()]
    if len(members) != 1:
        raise RuntimeError("OpenBao archive does not contain exactly one bao binary")
    source = handle.extractfile(members[0])
    if source is None:
        raise RuntimeError("cannot extract OpenBao binary")
    target = bundle / "bao"
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o700)
    try:
        while True:
            block = source.read(1024 * 1024)
            if not block:
                break
            os.write(fd, block)
        os.fsync(fd)
    finally:
        os.close(fd)
PY
  pct exec "$VMID" -- install -o root -g root -m 0755 "$GUEST_BOOTSTRAP/bao" /usr/local/bin/bao
  pct exec "$VMID" -- /usr/local/bin/bao version | grep -Fq 'OpenBao v2.6.1 '
  pct exec "$VMID" -- rm -- \
    "$GUEST_BOOTSTRAP/checksums.txt" "$GUEST_BOOTSTRAP/$OPENBAO_ARCHIVE" "$GUEST_BOOTSTRAP/bao"
}

create_openbao_account_and_configuration() {
  pct exec "$VMID" -- groupadd --system openbao
  pct exec "$VMID" -- useradd --system --gid openbao --home-dir /var/lib/openbao --shell /usr/sbin/nologin openbao
  pct exec "$VMID" -- install -d -o root -g openbao -m 0750 /etc/openbao
  pct exec "$VMID" -- install -d -o openbao -g openbao -m 0750 /var/lib/openbao

  pct exec "$VMID" -- python3 - <<'PY'
import os
import pathlib

files = {
    pathlib.Path("/etc/openbao/openbao.hcl"): (
        b'ui = true\ndisable_mlock = true\n\nstorage "postgresql" {\n  ha_enabled = "false"\n}\n\nlistener "tcp" {\n  address     = "127.0.0.1:8200"\n  tls_disable = true\n}\n\napi_addr = "http://127.0.0.1:8200"\n',
        0,
        0,
        0o640,
    ),
    pathlib.Path("/etc/systemd/system/openbao.service"): (
        b'[Unit]\nDescription=OpenBao\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=notify\nUser=openbao\nGroup=openbao\nEnvironmentFile=/etc/openbao/env\nExecStart=/usr/local/bin/bao server -config=/etc/openbao/openbao.hcl\nRestart=on-failure\nRestartSec=5\nUMask=0027\nMemorySwapMax=0\nNoNewPrivileges=true\nPrivateTmp=true\nPrivateDevices=true\nProtectHome=true\nProtectSystem=strict\nProtectKernelTunables=true\nProtectKernelModules=true\nProtectControlGroups=true\nRestrictSUIDSGID=true\nLockPersonality=true\nCapabilityBoundingSet=\nAmbientCapabilities=\nRestrictAddressFamilies=AF_UNIX AF_INET AF_INET6\nReadWritePaths=/var/lib/openbao\n\n[Install]\nWantedBy=multi-user.target\n',
        0,
        0,
        0o644,
    ),
}
openbao_gid = __import__("grp").getgrnam("openbao").gr_gid
files[pathlib.Path("/etc/openbao/openbao.hcl")] = (files[pathlib.Path("/etc/openbao/openbao.hcl")][0], 0, openbao_gid, 0o640)
for target, (payload, uid, gid, mode) in files.items():
    if target.exists() or target.is_symlink():
        raise RuntimeError(f"target already exists: {target}")
    temporary = target.with_name("." + target.name + ".ralf-openbao.tmp")
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, mode)
    try:
        os.fchown(fd, uid, gid)
        os.fchmod(fd, mode)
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
PY

  test_database_and_write_runtime_credential
  pct exec "$VMID" -- systemd-analyze verify /etc/systemd/system/openbao.service
  pct exec "$VMID" -- systemctl daemon-reload
  pct exec "$VMID" -- systemctl enable openbao.service
  pct exec "$VMID" -- systemctl start openbao.service
}

check_preinitialization_state() {
  [[ $(pct exec "$VMID" -- systemctl is-active openbao.service) == active ]]
  [[ $(pct exec "$VMID" -- systemctl show openbao.service -p NRestarts --value) == 0 ]]
  pct exec "$VMID" -- ss -ltn | awk '$4 ~ /:8200$/ {print $4}' | grep -Fxq '127.0.0.1:8200'
  [[ $(pct exec "$VMID" -- ss -ltn | awk '$4 ~ /:8200$/ {count++} END{print count+0}') == 1 ]]
  pct exec "$VMID" -- python3 - <<'PY'
import json
import urllib.error
import urllib.request

try:
    response = urllib.request.urlopen("http://127.0.0.1:8200/v1/sys/health")
except urllib.error.HTTPError as error:
    response = error
with response:
    state = json.load(response)
if state.get("initialized") is not False or state.get("sealed") is not True:
    raise RuntimeError("unexpected pre-initialization state")
PY
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -d openbao -Atqc \
    "SELECT to_regclass('public.openbao_kv_store') IS NOT NULL;") == t ]]
}

initialize_openbao() {
  /usr/bin/python3 - <<'PY'
import json
import os
import pathlib
import secrets
import stat
import subprocess

root = pathlib.Path("/secrets")
for component in ("openbao", "bootstrap"):
    target = root / component
    target.mkdir(mode=0o700)
    if target.is_symlink():
        raise RuntimeError("symlink in OpenBao secrets path")
    st = target.stat()
    if st.st_uid != 0 or st.st_gid != 0 or stat.S_IMODE(st.st_mode) != 0o700:
        raise RuntimeError("unsafe OpenBao secrets directory")
    root = target

result = subprocess.run(
    ["pct", "exec", "102", "--", "env", "BAO_ADDR=http://127.0.0.1:8200", "/usr/local/bin/bao", "operator", "init", "-key-shares=5", "-key-threshold=3", "-format=json"],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    check=False,
)
if result.returncode:
    raise RuntimeError("redacted OpenBao initialization failure")
try:
    initialized = json.loads(result.stdout)
except (UnicodeDecodeError, json.JSONDecodeError) as error:
    raise RuntimeError("invalid OpenBao initialization response") from error
keys = initialized.get("unseal_keys_b64")
token = initialized.get("root_token")
if not isinstance(keys, list) or len(keys) != 5 or not all(isinstance(value, str) and value for value in keys):
    raise RuntimeError("unexpected OpenBao unseal key set")
if not isinstance(token, str) or not token:
    raise RuntimeError("missing OpenBao initial root token")

entries = [(f"unseal-key-{index}", value) for index, value in enumerate(keys, 1)]
entries.append(("initial-root-token", token))
directory_fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
try:
    for name, value in entries:
        temporary = f".{name}.tmp-{secrets.token_hex(16)}"
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=directory_fd)
        try:
            os.fchown(fd, 0, 0)
            os.fchmod(fd, 0o600)
            payload = value.encode("ascii")
            os.write(fd, payload)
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
}

unseal_openbao() {
  /usr/bin/python3 - <<'PY'
import json
import pathlib
import subprocess

guest_code = r'''
import json
import sys
import urllib.request

key = sys.stdin.buffer.read().decode("ascii")
payload = json.dumps({"key": key}).encode("utf-8")
request = urllib.request.Request(
    "http://127.0.0.1:8200/v1/sys/unseal",
    data=payload,
    headers={"Content-Type": "application/json"},
    method="POST",
)
with urllib.request.urlopen(request) as response:
    state = json.load(response)
if not isinstance(state.get("sealed"), bool):
    raise RuntimeError("invalid unseal response")
'''
for index in range(1, 4):
    key = pathlib.Path(f"/secrets/openbao/bootstrap/unseal-key-{index}").read_bytes()
    result = subprocess.run(
        ["pct", "exec", "102", "--", "python3", "-c", guest_code],
        input=key,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.returncode:
        raise RuntimeError(f"redacted OpenBao unseal failure at share {index}")
PY
}

check_initialized_unsealed() {
  pct exec "$VMID" -- python3 - <<'PY'
import json
import urllib.request

with urllib.request.urlopen("http://127.0.0.1:8200/v1/sys/health") as response:
    state = json.load(response)
if state.get("initialized") is not True or state.get("sealed") is not False:
    raise RuntimeError("OpenBao is not initialized and unsealed")
PY
}

verify_persistence_once() {
  pct exec "$VMID" -- systemctl restart openbao.service
  pct exec "$VMID" -- python3 - <<'PY'
import json
import time
import urllib.error
import urllib.request

for _ in range(30):
    try:
        try:
            response = urllib.request.urlopen("http://127.0.0.1:8200/v1/sys/health")
        except urllib.error.HTTPError as error:
            response = error
        with response:
            state = json.load(response)
        if state.get("initialized") is True and state.get("sealed") is True:
            break
    except Exception:
        pass
    time.sleep(1)
else:
    raise RuntimeError("OpenBao did not return sealed after restart")
PY
  unseal_openbao
  check_initialized_unsealed
}

cleanup_guest_bootstrap() {
  pct exec "$VMID" -- test ! -e "$GUEST_BOOTSTRAP/database-password"
  pct exec "$VMID" -- test ! -e "$GUEST_BOOTSTRAP/database.pgpass"
  pct exec "$VMID" -- rmdir -- "$GUEST_BOOTSTRAP"
}

final_validation() {
  [[ $(pct status "$VMID") == 'status: running' ]]
  [[ $(pct config "$VMID" | awk '/^onboot:/ {print $2}') == 1 ]]
  [[ $(pct exec "$VMID" -- systemctl is-active openbao.service) == active ]]
  [[ $(pct exec "$VMID" -- systemctl is-enabled openbao.service) == enabled ]]
  [[ $(pct exec "$VMID" -- systemctl show openbao.service -p NRestarts --value) == 0 ]]
  [[ $(pct exec "$VMID" -- systemctl show openbao.service -p MemorySwapMax --value) == 0 ]]
  [[ $(pct exec "$VMID" -- systemctl --failed --no-legend --plain | wc -l) -eq 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -Atqc \
    "SELECT count(*) FROM pg_stat_activity a JOIN pg_stat_ssl s USING(pid) WHERE usename='openbao' AND datname='openbao' AND client_addr='10.10.30.10' AND ssl;") -ge 1 ]]
  printf 'OpenBao 2.6.1 is running, initialized and unsealed with PostgreSQL storage\n'
}

require_root
preflight_repository
preflight_postgresql
preflight_target
create_lxc
start_and_check_guest
allow_openbao_database_client
install_guest_dependencies
stage_database_secret
install_openbao
create_openbao_account_and_configuration
check_preinitialization_state
initialize_openbao
unseal_openbao
check_initialized_unsealed
verify_persistence_once
cleanup_guest_bootstrap
final_validation
