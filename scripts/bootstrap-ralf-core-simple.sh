#!/usr/bin/env bash
set -euo pipefail

# One-shot bootstrap for the concrete RALF Core 0.1 reference deployment.
# It is not a recovery or upgrade tool and must not be run against the already
# provisioned VMID 100 or PostgreSQL allocation again.

readonly RALF_VMID=100
readonly POSTGRESQL_VMID=101
readonly RALF_ADDRESS=10.10.200.11
readonly DATABASE_SECRET=/secrets/database-service/allocations/ralf/application-password
readonly GUEST_BOOTSTRAP=/run/ralf-core-bootstrap
readonly LLAMA_TAG=b10332
readonly LLAMA_ASSET=llama-b10332-bin-ubuntu-x64.tar.gz
readonly LLAMA_SHA256=292abe6c313ec0cf5f3a2bedae61c287b2d30b3d466c0878262ed7dd29f8d362
readonly MODEL_FILE=Qwen3-4B-Q4_K_M.gguf
readonly MODEL_SHA256=7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5
readonly MODEL_SIZE=2497280256

repo_root=
host_workspace=

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n ${host_workspace:-} && -d $host_workspace ]]; then
    find "$host_workspace" -type f -exec chmod u+w -- {} + 2>/dev/null || true
    rm -r -- "$host_workspace"
  fi
  pct exec "$RALF_VMID" -- rm -f -- \
    "$GUEST_BOOTSTRAP/database-password" \
    "$GUEST_BOOTSTRAP/ralf_core-0.1.0-py3-none-any.whl" 2>/dev/null || true
  pct exec "$POSTGRESQL_VMID" -- rm -f -- \
    "$GUEST_BOOTSTRAP/database-password" \
    "$GUEST_BOOTSTRAP/0001-conversation.sql" 2>/dev/null || true
}

trap cleanup EXIT

preflight() {
  local guest_ip net0

  [[ $EUID -eq 0 ]] || die 'run as root'
  repo_root=$(git rev-parse --show-toplevel)
  [[ -z $(git -C "$repo_root" status --short) ]] || die 'repository is not clean'
  [[ $(git -C "$repo_root" rev-parse HEAD) == $(git -C "$repo_root" rev-parse origin/main) ]] ||
    die 'HEAD does not match origin/main'

  [[ $(pct status "$RALF_VMID") == 'status: running' ]] || die 'VMID 100 is not running'
  [[ $(pct config "$RALF_VMID" | sed -n 's/^hostname: //p') == ralf-standalone ]] || die 'unexpected hostname'
  net0=$(pct config "$RALF_VMID" | sed -n 's/^net0: //p')
  [[ $net0 == *'name=eth0'* && $net0 == *'ip=dhcp'* && $net0 == *'hwaddr='* ]] ||
    die 'VMID 100 is not in the expected DHCP source state'
  [[ $(pct config "$RALF_VMID" | sed -n 's/^onboot: //p') != 1 ]] || die 'onboot already enabled'
  guest_ip=$(pct exec "$RALF_VMID" -- ip -4 -o address show dev eth0 scope global)
  [[ $guest_ip == *"$RALF_ADDRESS/16"* ]] || die 'guest does not hold the expected DHCP address'
  pct exec "$RALF_VMID" -- ip -4 route show default | grep -Fq 'default via 10.10.0.1 '
  [[ $(pct exec "$RALF_VMID" -- systemctl is-active ralf-bootstrap.service) == active ]]
  [[ $(pct exec "$RALF_VMID" -- systemctl is-enabled ralf-bootstrap.service) == enabled ]]
  ! pct exec "$RALF_VMID" -- ss -lnt | grep -Eq '127\.0\.0\.1:(8081|8090)\b' ||
    die 'RALF runtime port already in use'

  [[ $(pct status "$POSTGRESQL_VMID") == 'status: running' ]] || die 'PostgreSQL LXC is not running'
  [[ $(pct exec "$POSTGRESQL_VMID" -- systemctl is-active postgresql.service) == active ]]
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- pg_isready -q
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc 'SHOW ssl;') == on ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc 'SHOW password_encryption;') == scram-sha-256 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc "SELECT count(*) FROM pg_database WHERE datname='ralf';") == 0 ]]
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAtqc "SELECT count(*) FROM pg_roles WHERE rolname IN ('ralf','ralf_owner');") == 0 ]]
  [[ ! -e $DATABASE_SECRET && ! -L $DATABASE_SECRET ]]

  for vmid in 101 102 103 104 105; do
    [[ $(pct status "$vmid") == 'status: running' ]] || die "VMID $vmid is not running"
    ! pct pending "$vmid" | grep -q '^pending ' || die "VMID $vmid has pending changes"
  done
}

configure_vmid100_network() {
  local current new
  current=$(pct config "$RALF_VMID" | sed -n 's/^net0: //p')
  new=${current/ip=dhcp/ip=$RALF_ADDRESS\/16}
  new="$new,gw=10.10.0.1"
  pct set "$RALF_VMID" --net0 "$new" --onboot 1
  [[ $(pct config "$RALF_VMID" | sed -n 's/^net0: //p') == "$new" ]]
  [[ $(pct config "$RALF_VMID" | sed -n 's/^onboot: //p') == 1 ]]
  pct reboot "$RALF_VMID" --timeout 120
  for _ in $(seq 1 60); do
    if [[ $(pct status "$RALF_VMID" 2>/dev/null) == 'status: running' ]] &&
      pct exec "$RALF_VMID" -- systemctl is-system-running 2>/dev/null | grep -Fxq running; then
      break
    fi
    sleep 2
  done
  pct exec "$RALF_VMID" -- ip -4 -o address show dev eth0 scope global | grep -Fq "$RALF_ADDRESS/16"
  pct exec "$RALF_VMID" -- ip -4 route show default | grep -Fq 'default via 10.10.0.1 '
  [[ $(pct exec "$RALF_VMID" -- systemctl is-active ralf-bootstrap.service) == active ]]
}

create_database_secret() {
  install -d -o root -g root -m 0700 /secrets/database-service/allocations/ralf
  python3 - "$DATABASE_SECRET" <<'PY'
import os
import secrets
import sys

path = sys.argv[1]
value = secrets.token_urlsafe(48).encode('ascii')
if len(value) != 64:
    raise RuntimeError('unexpected token length')
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
try:
    os.write(fd, value)
    os.fsync(fd)
finally:
    os.close(fd)
directory_fd = os.open(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
try:
    os.fsync(directory_fd)
finally:
    os.close(directory_fd)
PY
  chown root:root "$DATABASE_SECRET"
  [[ $(stat -Lc '%U:%G %a %s' "$DATABASE_SECRET") == 'root:root 600 64' ]]
}

create_database_allocation() {
  pct exec "$POSTGRESQL_VMID" -- install -d -o root -g root -m 0700 "$GUEST_BOOTSTRAP"
  pct push "$POSTGRESQL_VMID" "$DATABASE_SECRET" "$GUEST_BOOTSTRAP/database-password" --perms 0600
  pct exec "$POSTGRESQL_VMID" -- python3 - <<'PY'
import subprocess
from pathlib import Path

password = Path('/run/ralf-core-bootstrap/database-password').read_text(encoding='ascii')
if not password or not password.isascii() or any(c.isspace() for c in password):
    raise RuntimeError('invalid database secret')
sql = f'''\
CREATE ROLE ralf_owner NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
CREATE ROLE ralf LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD '{password}';
'''
result = subprocess.run(
    ['runuser', '-u', 'postgres', '--', 'psql', '-X', '-v', 'ON_ERROR_STOP=1', '-d', 'postgres'],
    input=sql.encode('utf-8'), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=False,
)
if result.returncode:
    raise RuntimeError('role creation failed')
PY
  pct exec "$POSTGRESQL_VMID" -- rm -f -- "$GUEST_BOOTSTRAP/database-password"
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- createdb \
    --owner=ralf_owner --encoding=UTF8 --template=template0 ralf
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d ralf <<'SQL'
REVOKE CONNECT ON DATABASE ralf FROM PUBLIC;
GRANT CONNECT ON DATABASE ralf TO ralf;
ALTER SCHEMA public OWNER TO ralf_owner;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO ralf;
SQL

  pct exec "$POSTGRESQL_VMID" -- python3 - <<'PY'
import os
from pathlib import Path

path = Path('/etc/postgresql/18/main/pg_hba.conf')
rule = 'hostssl ralf ralf 10.10.200.11/32 scram-sha-256'
text = path.read_text(encoding='utf-8')
active = [line.strip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith('#')]
if active.count(rule):
    raise RuntimeError('RALF HBA rule already exists')
expected = {
    'hostssl openbao openbao 10.10.30.10/32 scram-sha-256',
    'hostssl gitea gitea 10.10.40.10/32 scram-sha-256',
    'hostssl semaphore semaphore 10.10.100.10/32 scram-sha-256',
    'hostssl nodered nodered 10.10.100.20/32 scram-sha-256',
}
for item in expected:
    if active.count(item) != 1:
        raise RuntimeError('unexpected existing HBA rules')
st = path.stat()
temporary = path.with_name('.pg_hba.conf.ralf-core.tmp')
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
  pct exec "$POSTGRESQL_VMID" -- pg_ctlcluster 18 main reload
}

apply_schema() {
  pct push "$POSTGRESQL_VMID" "$repo_root/migrations/ralf-core/0001-conversation.sql" \
    "$GUEST_BOOTSTRAP/0001-conversation.sql" --perms 0600
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 \
    -d ralf -f "$GUEST_BOOTSTRAP/0001-conversation.sql"
  pct exec "$POSTGRESQL_VMID" -- rm -f -- "$GUEST_BOOTSTRAP/0001-conversation.sql"
  pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d ralf <<'SQL'
ALTER TABLE schema_migrations OWNER TO ralf_owner;
ALTER TABLE conversations OWNER TO ralf_owner;
ALTER TABLE messages OWNER TO ralf_owner;
GRANT SELECT, INSERT, UPDATE, DELETE ON schema_migrations, conversations, messages TO ralf;
SQL
}

install_guest_prerequisites() {
  pct exec "$RALF_VMID" -- apt-get update
  pct exec "$RALF_VMID" -- env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl libgomp1 postgresql-client-18 python3 python3-venv unzip
}

build_core_wheel() {
  host_workspace=$(mktemp -d /run/ralf-core-build.XXXXXX)
  python3 -m venv "$host_workspace/venv"
  "$host_workspace/venv/bin/pip" install --disable-pip-version-check --quiet build
  "$host_workspace/venv/bin/python" -m build --wheel --outdir "$host_workspace/wheels" "$repo_root"
  "$host_workspace/venv/bin/pip" install --disable-pip-version-check --quiet \
    --target "$host_workspace/check" "$host_workspace/wheels/ralf_core-0.1.0-py3-none-any.whl"
  pct exec "$RALF_VMID" -- install -d -o root -g root -m 0700 "$GUEST_BOOTSTRAP"
  pct push "$RALF_VMID" "$host_workspace/wheels/ralf_core-0.1.0-py3-none-any.whl" \
    "$GUEST_BOOTSTRAP/ralf_core-0.1.0-py3-none-any.whl" --perms 0600
}

install_model_runtime() {
  pct exec "$RALF_VMID" -- groupadd --system ralf-model
  pct exec "$RALF_VMID" -- useradd --system --gid ralf-model --home-dir /var/lib/ralf/model-runtime \
    --shell /usr/sbin/nologin ralf-model
  pct exec "$RALF_VMID" -- install -d -o root -g root -m 0755 /opt/ralf/model-runtime
  pct exec "$RALF_VMID" -- install -d -o root -g ralf-model -m 0750 /var/lib/ralf/models
  pct exec "$RALF_VMID" -- install -d -o ralf-model -g ralf-model -m 0750 /var/lib/ralf/model-runtime
  pct exec "$RALF_VMID" -- curl --fail --location --proto '=https' --tlsv1.2 \
    --output "$GUEST_BOOTSTRAP/$LLAMA_ASSET" \
    "https://github.com/ggml-org/llama.cpp/releases/download/$LLAMA_TAG/$LLAMA_ASSET"
  pct exec "$RALF_VMID" -- sh -c "printf '%s  %s\n' '$LLAMA_SHA256' '$GUEST_BOOTSTRAP/$LLAMA_ASSET' | sha256sum -c -"
  pct exec "$RALF_VMID" -- tar -xzf "$GUEST_BOOTSTRAP/$LLAMA_ASSET" -C "$GUEST_BOOTSTRAP"
  pct exec "$RALF_VMID" -- mv "$GUEST_BOOTSTRAP/llama-$LLAMA_TAG" "/opt/ralf/model-runtime/$LLAMA_TAG"
  pct exec "$RALF_VMID" -- ln -s "$LLAMA_TAG" /opt/ralf/model-runtime/current
  pct exec "$RALF_VMID" -- rm -f -- "$GUEST_BOOTSTRAP/$LLAMA_ASSET"

  pct exec "$RALF_VMID" -- curl --fail --location --proto '=https' --tlsv1.2 \
    --output "$GUEST_BOOTSTRAP/$MODEL_FILE" \
    "https://huggingface.co/Qwen/Qwen3-4B-GGUF/resolve/main/$MODEL_FILE"
  pct exec "$RALF_VMID" -- sh -c "printf '%s  %s\n' '$MODEL_SHA256' '$GUEST_BOOTSTRAP/$MODEL_FILE' | sha256sum -c -"
  [[ $(pct exec "$RALF_VMID" -- stat -c '%s' "$GUEST_BOOTSTRAP/$MODEL_FILE") == "$MODEL_SIZE" ]]
  pct exec "$RALF_VMID" -- install -o root -g ralf-model -m 0640 \
    "$GUEST_BOOTSTRAP/$MODEL_FILE" "/var/lib/ralf/models/$MODEL_FILE"
  pct exec "$RALF_VMID" -- rm -f -- "$GUEST_BOOTSTRAP/$MODEL_FILE"
  pct exec "$RALF_VMID" -- /opt/ralf/model-runtime/current/llama-server --help | grep -Fq -- '--jinja'
}

install_core() {
  pct exec "$RALF_VMID" -- groupadd --system ralf-core
  pct exec "$RALF_VMID" -- useradd --system --gid ralf-core --home-dir /var/lib/ralf/core \
    --shell /usr/sbin/nologin ralf-core
  pct exec "$RALF_VMID" -- install -d -o root -g root -m 0755 /opt/ralf/core
  pct exec "$RALF_VMID" -- install -d -o ralf-core -g ralf-core -m 0750 /var/lib/ralf/core
  pct exec "$RALF_VMID" -- install -d -o root -g ralf-core -m 0750 /etc/ralf/core /etc/ralf/core/secrets
  pct exec "$RALF_VMID" -- chmod 0751 /etc/ralf
  pct exec "$RALF_VMID" -- python3 -m venv /opt/ralf/core/venv
  pct exec "$RALF_VMID" -- /opt/ralf/core/venv/bin/pip install --disable-pip-version-check \
    "$GUEST_BOOTSTRAP/ralf_core-0.1.0-py3-none-any.whl"
  pct exec "$RALF_VMID" -- /opt/ralf/core/venv/bin/pip check
  pct exec "$RALF_VMID" -- ln -s /opt/ralf/core/venv/bin/ralf /usr/local/bin/ralf
  pct exec "$RALF_VMID" -- rm -f -- "$GUEST_BOOTSTRAP/ralf_core-0.1.0-py3-none-any.whl"

  pct push "$RALF_VMID" "$DATABASE_SECRET" "$GUEST_BOOTSTRAP/database-password" --perms 0600
  pct exec "$RALF_VMID" -- install -o root -g ralf-core -m 0640 \
    "$GUEST_BOOTSTRAP/database-password" /etc/ralf/core/secrets/database-password
  pct exec "$RALF_VMID" -- rm -f -- "$GUEST_BOOTSTRAP/database-password"
  pct push "$RALF_VMID" "$repo_root/deploy/ralf-core/system-prompt.txt" \
    /etc/ralf/core/system-prompt.txt --perms 0640
  pct exec "$RALF_VMID" -- chown root:ralf-core /etc/ralf/core/system-prompt.txt
  pct exec "$RALF_VMID" -- python3 - <<'PY'
import os
from pathlib import Path

content = '''schema_version = 1

[database]
host = "10.10.20.10"
port = 5432
name = "ralf"
user = "ralf"
password_file = "/etc/ralf/core/secrets/database-password"
sslmode = "require"
connect_timeout_seconds = 10

[model]
base_url = "http://127.0.0.1:8081"
model = "Qwen3-4B-Q4_K_M"
timeout_seconds = 300
max_tokens = 256
temperature = 0.7
top_p = 0.9

[conversation]
max_history_messages = 20
max_history_characters = 16000

[web]
host = "127.0.0.1"
port = 8090
'''
path = Path('/etc/ralf/core/config.toml')
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o640)
try:
    import grp
    os.fchown(fd, 0, grp.getgrnam('ralf-core').gr_gid)
    os.write(fd, content.encode())
    os.fsync(fd)
finally:
    os.close(fd)
PY
}

install_services() {
  pct exec "$RALF_VMID" -- python3 - <<'PY'
from pathlib import Path

units = {
'/etc/systemd/system/ralf-model.service': '''[Unit]
Description=RALF local model server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ralf-model
Group=ralf-model
WorkingDirectory=/var/lib/ralf/model-runtime
Environment=HOME=/var/lib/ralf/model-runtime
ExecStart=/opt/ralf/model-runtime/current/llama-server --model /var/lib/ralf/models/Qwen3-4B-Q4_K_M.gguf --host 127.0.0.1 --port 8081 --ctx-size 4096 --threads 4 --parallel 1 --jinja
Restart=on-failure
RestartSec=5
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
ReadWritePaths=/var/lib/ralf/model-runtime

[Install]
WantedBy=multi-user.target
''',
'/etc/systemd/system/ralf-core.service': '''[Unit]
Description=RALF Core
After=network-online.target ralf-model.service
Wants=network-online.target
Requires=ralf-model.service

[Service]
Type=notify
User=ralf-core
Group=ralf-core
WorkingDirectory=/var/lib/ralf/core
Environment=HOME=/var/lib/ralf/core
ExecStart=/opt/ralf/core/venv/bin/gunicorn --workers 1 --threads 4 --bind 127.0.0.1:8090 --timeout 360 --no-control-socket --access-logfile - --error-logfile - ralf_core.wsgi:app
Restart=on-failure
RestartSec=5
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
ReadWritePaths=/var/lib/ralf/core

[Install]
WantedBy=multi-user.target
''',
}
for name, content in units.items():
    path = Path(name)
    if path.exists() or path.is_symlink():
        raise RuntimeError(f'unit already exists: {name}')
    path.write_text(content, encoding='utf-8')
    path.chmod(0o644)
PY
  pct exec "$RALF_VMID" -- systemctl daemon-reload
  pct exec "$RALF_VMID" -- systemctl enable ralf-model.service
  pct exec "$RALF_VMID" -- systemctl start ralf-model.service
  for _ in $(seq 1 150); do
    if pct exec "$RALF_VMID" -- curl -fsS http://127.0.0.1:8081/health >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done
  pct exec "$RALF_VMID" -- curl -fsS http://127.0.0.1:8081/health >/dev/null
  pct exec "$RALF_VMID" -- systemctl enable ralf-core.service
  pct exec "$RALF_VMID" -- systemctl start ralf-core.service
}

verify_and_converse() {
  local conversation_id
  pct exec "$RALF_VMID" -- runuser -u ralf-core -- /opt/ralf/core/venv/bin/ralf status
  conversation_id=$(pct exec "$RALF_VMID" -- runuser -u ralf-core -- \
    /opt/ralf/core/venv/bin/ralf ask 'Funktionstest: Stelle dich in einem kurzen Satz als lokalen Assistenten vor.' |
    sed -n 's/^Conversation-ID: //p')
  [[ $conversation_id =~ ^[0-9a-f-]{36}$ ]]
  pct exec "$RALF_VMID" -- runuser -u ralf-core -- /opt/ralf/core/venv/bin/ralf \
    ask --conversation "$conversation_id" 'Funktionstest: Nenne das Thema meiner vorherigen Nachricht.'
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAt -d ralf \
    -c "SELECT count(*) FROM messages WHERE conversation_id='$conversation_id';") == 4 ]]
  pct exec "$RALF_VMID" -- systemctl restart ralf-core.service
  pct exec "$RALF_VMID" -- runuser -u ralf-core -- /opt/ralf/core/venv/bin/ralf show "$conversation_id"
  pct exec "$RALF_VMID" -- runuser -u ralf-core -- /opt/ralf/core/venv/bin/ralf \
    ask --conversation "$conversation_id" 'Funktionstest: Bestätige kurz, dass du den Gesprächskontext erhalten hast.'
  [[ $(pct exec "$POSTGRESQL_VMID" -- runuser -u postgres -- psql -XAt -d ralf \
    -c "SELECT count(*) FROM messages WHERE conversation_id='$conversation_id';") == 6 ]]
  pct exec "$RALF_VMID" -- curl -fsS http://127.0.0.1:8090/healthz
  pct exec "$RALF_VMID" -- ss -lnt | grep -Fq '127.0.0.1:8081'
  pct exec "$RALF_VMID" -- ss -lnt | grep -Fq '127.0.0.1:8090'
  [[ $(pct exec "$RALF_VMID" -- systemctl --failed --no-legend --plain | wc -l) -eq 0 ]]
}

main() {
  preflight
  configure_vmid100_network
  create_database_secret
  create_database_allocation
  apply_schema
  install_guest_prerequisites
  build_core_wheel
  install_model_runtime
  install_core
  install_services
  verify_and_converse
}

main "$@"
