#!/usr/bin/env bash
set -euo pipefail

# One-shot bootstrap for the concrete postgresql-main reference LXC.
# It is intentionally neither a repair tool nor a general installer.

readonly VMID=101
readonly HOSTNAME=postgresql-main
readonly TEMPLATE=local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst
readonly STORAGE=local-lvm
readonly BRIDGE=vmbr0
readonly GUEST_TMP=/run/ralf-postgresql-simple
readonly ALLOCATIONS=(gitea openbao semaphore nodered)

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_root() {
  [[ ${EUID} -eq 0 ]] || die "run as root"
}

preflight() {
  local repo_root available_kib allocation_id path

  repo_root=$(git rev-parse --show-toplevel)
  [[ -z $(git -C "$repo_root" status --short) ]] || die "repository is not clean"
  [[ $(git -C "$repo_root" rev-parse HEAD) == $(git -C "$repo_root" rev-parse origin/main) ]] ||
    die "HEAD does not match origin/main"

  ! pct status "$VMID" >/dev/null 2>&1 || die "VMID $VMID already exists"
  [[ ! -e /etc/pve/lxc/101.conf ]] || die "LXC configuration already exists"
  ! pct list | awk 'NR > 1 {print $3}' | grep -Fxq "$HOSTNAME" || die "hostname already exists"
  ! lvs --noheadings -o lv_name | tr -d ' ' | grep -Eq '^vm-101-' || die "VMID storage volume exists"
  [[ ! -e /var/lib/lxc/101 ]] || die "LXC filesystem path already exists"

  pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" && $3 == "active" {found=1} END {exit !found}' ||
    die "$STORAGE is not active"
  available_kib=$(pvesm status --storage "$STORAGE" | awk '$1 == "local-lvm" {print $6}')
  [[ $available_kib =~ ^[0-9]+$ ]] || die "cannot determine free storage"
  (( available_kib >= 100 * 1024 * 1024 )) || die "less than 100 GiB available"
  ip link show dev "$BRIDGE" >/dev/null 2>&1 || die "$BRIDGE is missing"
  [[ -f $(pvesm path "$TEMPLATE") ]] || die "Ubuntu 26.04 template is missing"

  for path in \
    /secrets \
    /secrets/database-service \
    /secrets/database-service/allocations; do
    [[ ! -L $path ]] || die "symlink in secrets path: $path"
  done
  for allocation_id in "${ALLOCATIONS[@]}"; do
    path="/secrets/database-service/allocations/$allocation_id"
    [[ ! -L $path ]] || die "symlink in secrets path: $path"
    [[ ! -e $path/application-password ]] || die "secret already exists for $allocation_id"
  done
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
      --cores 4 \
      --memory 8192 \
      --swap 2048 \
      --rootfs "$STORAGE:100" \
      --net0 "name=eth0,bridge=$BRIDGE,ip=10.10.20.10/16,gw=10.10.0.1,type=veth,firewall=1" \
      --nameserver 10.10.0.1 \
      --onboot 1 \
      --start 0
  )

  [[ $(pct status "$VMID") == 'status: stopped' ]] || die "new LXC is not stopped"
  pct config "$VMID" | grep -Fxq 'arch: amd64'
  pct config "$VMID" | grep -Fxq 'cores: 4'
  pct config "$VMID" | grep -Fxq 'features: nesting=1'
  pct config "$VMID" | grep -Fxq 'hostname: postgresql-main'
  pct config "$VMID" | grep -Fxq 'memory: 8192'
  pct config "$VMID" | grep -Fxq 'nameserver: 10.10.0.1'
  pct config "$VMID" | grep -Fxq 'onboot: 1'
  pct config "$VMID" | grep -Fxq 'ostype: ubuntu'
  pct config "$VMID" | grep -Fxq 'rootfs: local-lvm:vm-101-disk-0,size=100G'
  pct config "$VMID" | grep -Fxq 'swap: 2048'
  pct config "$VMID" | grep -Fxq 'unprivileged: 1'
  pct config "$VMID" | grep -Eq '^net0: name=eth0,bridge=vmbr0,firewall=1,gw=10\.10\.0\.1,hwaddr=[^,]+,ip=10\.10\.20\.10/16,type=veth$'
  [[ -z $(pct pending "$VMID" | sed -n '2,$p') ]] || die "new LXC has pending changes"
  [[ $(stat -c '%a' /var/lib/lxc/101) != 700 ]]
  [[ $(stat -c '%a' /var/lib/lxc/101/rootfs) != 700 ]]
}

start_and_check_guest() {
  local attempt=0 state ipv4 route ready=0

  pct start "$VMID"
  while (( attempt < 60 )); do
    attempt=$((attempt + 1))
    state=$(pct exec "$VMID" -- systemctl is-system-running 2>/dev/null || true)
    ipv4=$(pct exec "$VMID" -- ip -o -4 address show dev eth0 scope global 2>/dev/null || true)
    route=$(pct exec "$VMID" -- ip -4 route show default 2>/dev/null || true)
    if [[ $state == running && $ipv4 == *'10.10.20.10/16'* && $route == *'default via 10.10.0.1 '* ]]; then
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

install_postgresql() {
  if pct exec "$VMID" -- sh -c \
    'grep -RilE "apt\.postgresql\.org|postgresql\.org/pub/repos/apt|PGDG" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null'; then
    die "PGDG source is present"
  fi

  pct exec "$VMID" -- apt-get update
  pct exec "$VMID" -- env DEBIAN_FRONTEND=noninteractive \
    apt-get -y --no-install-recommends install postgresql-18 postgresql-client-18

  pct exec "$VMID" -- dpkg-query -W postgresql-18 postgresql-client-18 >/dev/null
  [[ $(pct exec "$VMID" -- pg_lsclusters --no-header | wc -l) -eq 1 ]]
  pct exec "$VMID" -- pg_lsclusters --no-header | grep -Eq '^18 main 5432 online '
  [[ $(pct exec "$VMID" -- systemctl is-active postgresql.service) == active ]]
  pct exec "$VMID" -- runuser -u postgres -- pg_isready >/dev/null

  local changed=0
  if [[ $(pct exec "$VMID" -- runuser -u postgres -- psql -Atqc 'SHOW listen_addresses;') != localhost ]]; then
    pct exec "$VMID" -- pg_conftool 18 main set listen_addresses localhost
    changed=1
  fi
  if [[ $(pct exec "$VMID" -- runuser -u postgres -- psql -Atqc 'SHOW password_encryption;') != scram-sha-256 ]]; then
    pct exec "$VMID" -- pg_conftool 18 main set password_encryption scram-sha-256
    changed=1
  fi
  if (( changed == 1 )); then
    pct exec "$VMID" -- systemctl restart postgresql.service
  fi

  [[ $(pct exec "$VMID" -- runuser -u postgres -- psql -Atqc 'SHOW listen_addresses;') == localhost ]]
  [[ $(pct exec "$VMID" -- runuser -u postgres -- psql -Atqc 'SHOW password_encryption;') == scram-sha-256 ]]
  ! pct exec "$VMID" -- ss -ltn | grep ':5432' | grep -Eq '0\.0\.0\.0|10\.10\.'
}

create_host_secrets() {
  /usr/bin/python3 - <<'PY'
import os
import secrets
import stat

components = ("secrets", "database-service", "allocations")
allocations = ("gitea", "openbao", "semaphore", "nodered")
os.umask(0o077)
fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
opened = [fd]
try:
    for component in components:
        try:
            os.mkdir(component, 0o700, dir_fd=fd)
        except FileExistsError:
            pass
        fd = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
        opened.append(fd)
        st = os.fstat(fd)
        if st.st_uid != 0 or st.st_gid != 0 or stat.S_IMODE(st.st_mode) != 0o700:
            raise RuntimeError(f"unsafe directory: {component}")

    allocations_fd = fd
    for allocation in allocations:
        os.mkdir(allocation, 0o700, dir_fd=allocations_fd)
        allocation_fd = os.open(allocation, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=allocations_fd)
        opened.append(allocation_fd)
        value = secrets.token_urlsafe(48).encode("ascii")
        temporary = f".application-password.tmp-{secrets.token_hex(16)}"
        secret_fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=allocation_fd)
        try:
            os.fchown(secret_fd, 0, 0)
            os.fchmod(secret_fd, 0o600)
            written = 0
            while written < len(value):
                written += os.write(secret_fd, value[written:])
            os.fsync(secret_fd)
        finally:
            os.close(secret_fd)
        try:
            os.link(temporary, "application-password", src_dir_fd=allocation_fd, dst_dir_fd=allocation_fd, follow_symlinks=False)
            os.fsync(allocation_fd)
        finally:
            os.unlink(temporary, dir_fd=allocation_fd)
finally:
    for current_fd in reversed(opened):
        os.close(current_fd)
PY
}

provision_allocations() {
  local allocation_id

  pct exec "$VMID" -- install -d -o root -g root -m 0700 "$GUEST_TMP"
  cleanup_guest_secrets() {
    pct exec "$VMID" -- rm -rf -- "$GUEST_TMP"
  }
  trap cleanup_guest_secrets EXIT

  for allocation_id in "${ALLOCATIONS[@]}"; do
    pct push "$VMID" \
      "/secrets/database-service/allocations/$allocation_id/application-password" \
      "$GUEST_TMP/$allocation_id.application-password" \
      --perms 0600
    pct exec "$VMID" -- chown root:root "$GUEST_TMP/$allocation_id.application-password"
  done

  pct exec "$VMID" -- python3 - <<'PY'
import pathlib
import subprocess

allocations = ("gitea", "openbao", "semaphore", "nodered")
bundle = pathlib.Path("/run/ralf-postgresql-simple")

def psql(sql, database="postgres"):
    result = subprocess.run(
        ["runuser", "-u", "postgres", "--", "psql", "-X", "--no-psqlrc", "--set", "ON_ERROR_STOP=1", "--dbname", database],
        input=sql, text=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )
    if result.returncode:
        raise RuntimeError(f"redacted psql failure for {database}")

passwords = {name: (bundle / f"{name}.application-password").read_text(encoding="ascii") for name in allocations}
statements = ["BEGIN;"]
for name in allocations:
    owner = f"{name}_owner"
    password = passwords[name].replace("'", "''")
    statements += [
        f"CREATE ROLE {owner} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;",
        f"CREATE ROLE {name} LOGIN INHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD '{password}';",
        f"GRANT {owner} TO {name};",
    ]
statements.append("COMMIT;")
psql("\n".join(statements))

for name in allocations:
    owner = f"{name}_owner"
    psql(f"CREATE DATABASE {name} WITH OWNER {owner} ENCODING 'UTF8' TEMPLATE template0;")
    psql(f"REVOKE CONNECT ON DATABASE {name} FROM PUBLIC;\nGRANT CONNECT ON DATABASE {name} TO {owner};\nGRANT CONNECT ON DATABASE {name} TO {name};")
    psql(f"ALTER SCHEMA public OWNER TO {owner};\nREVOKE ALL ON SCHEMA public FROM PUBLIC;\nGRANT USAGE, CREATE ON SCHEMA public TO {name};", name)
PY

  validate_allocations
  cleanup_guest_secrets
  trap - EXIT
}

validate_allocations() {
  pct exec "$VMID" -- python3 - <<'PY'
import os
import pathlib
import subprocess

allocations = ("gitea", "openbao", "semaphore", "nodered")
bundle = pathlib.Path("/run/ralf-postgresql-simple")

for name in allocations:
    password = (bundle / f"{name}.application-password").read_text(encoding="ascii")
    pgpass = bundle / f"{name}.pgpass"
    pgpass.write_text(f"127.0.0.1:5432:*:{name}:{password}\n", encoding="ascii")
    os.chmod(pgpass, 0o600)
    env = {"PATH": "/usr/bin:/bin", "PGPASSFILE": str(pgpass), "PGCONNECT_TIMEOUT": "5"}
    own = subprocess.run(
        ["psql", "-X", "--no-psqlrc", "--set", "ON_ERROR_STOP=1", "--host", "127.0.0.1", "--username", name, "--dbname", name],
        input="CREATE TABLE ralf_bootstrap_validation(value integer NOT NULL);\nINSERT INTO ralf_bootstrap_validation VALUES (1);\nDROP TABLE ralf_bootstrap_validation;\n",
        text=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env,
    )
    if own.returncode:
        raise RuntimeError(f"redacted own-allocation validation failure for {name}")
    for foreign in allocations:
        if foreign == name:
            continue
        cross = subprocess.run(
            ["psql", "-X", "--no-psqlrc", "--host", "127.0.0.1", "--username", name, "--dbname", foreign, "--command", "SELECT 1;"],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env,
        )
        if cross.returncode == 0:
            raise RuntimeError(f"cross-allocation access unexpectedly succeeded for {name}")
PY
}

final_validation() {
  [[ $(pct status "$VMID") == 'status: running' ]]
  [[ $(pct config "$VMID" | awk '/^onboot:/ {print $2}') == 1 ]]
  [[ $(pct exec "$VMID" -- systemctl is-active postgresql.service) == active ]]
  pct exec "$VMID" -- runuser -u postgres -- pg_isready >/dev/null
  [[ $(pct exec "$VMID" -- systemctl --failed --no-legend --plain | wc -l) -eq 0 ]]
  pct exec "$VMID" -- test ! -e "$GUEST_TMP"
  printf 'postgresql-main is running with four locally isolated allocations\n'
}

require_root
preflight
create_lxc
start_and_check_guest
install_postgresql
create_host_secrets
provision_allocations
final_validation
