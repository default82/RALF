#!/usr/bin/env bash
set -euo pipefail

# One-shot bootstrap for the concrete VMID 106 GPU deployment. This is not a
# recovery, upgrade, or general installation tool. It must never be run against
# the already provisioned VMID 106.

readonly VMID=106
readonly CORE_VMID=100
readonly GPU_ADDRESS=10.10.90.10
readonly CORE_ADDRESS=10.10.200.11
readonly HOST_ADDRESS=10.10.10.15
readonly IMAGE=ubuntu-26.04-server-cloudimg-amd64.img
readonly IMAGE_SHA256=9dc7c5363c0146a08ba0c9aa834d82c2c6dfbb1c471ad9a2f0aba1189e21be05
readonly VLLM_WHEEL=vllm-0.25.1-cp38-abi3-manylinux_2_28_x86_64.whl
readonly VLLM_SHA256=16fc7a28df1576eb6f7ca0455026551b8f9adb674c19c66059359ef3e964bd1e
readonly MODEL_ID=Qwen/Qwen3-30B-A3B-GPTQ-Int4
readonly MODEL_COMMIT=9b534e4318b7ebc3c961a839f13eb18b1833f441
readonly MODEL_MANIFEST_SHA256=dc565f965df4074447f8bc3bb257b4b978d59ad618c3f246483c5e9dd2692fc7
readonly SSH_DIR=/secrets/ralf/model-vm/ssh
readonly SSH_KEY=$SSH_DIR/id_ed25519
readonly API_KEY=/secrets/ralf/model/vllm-api-key

workspace=
known_hosts=

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n ${workspace:-} && -d $workspace ]]; then
    find "$workspace" -type f -exec chmod u+w -- {} + 2>/dev/null || true
    rm -r -- "$workspace"
  fi
}
trap cleanup EXIT

ssh_guest() {
  ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$known_hosts" ubuntu@"$GPU_ADDRESS" "$@"
}

preflight() {
  [[ $EUID -eq 0 ]] || die 'run as root on the Proxmox host'
  [[ $(git rev-parse --abbrev-ref HEAD) == agent/ralf-main-vllm-a5000 ]] || die 'wrong branch'
  [[ -z $(git status --short) ]] || die 'repository is not clean'
  ! qm status "$VMID" >/dev/null 2>&1 || die 'VMID 106 already exists'
  [[ ! -e $SSH_KEY && ! -L $SSH_KEY ]] || die 'dedicated SSH key already exists'
  [[ ! -e $API_KEY && ! -L $API_KEY ]] || die 'vLLM API key already exists'
  [[ $(readlink -f /sys/bus/pci/devices/0000:02:00.0/driver) == /sys/bus/pci/drivers/vfio-pci ]]
  [[ $(readlink -f /sys/bus/pci/devices/0000:02:00.1/driver) == /sys/bus/pci/drivers/vfio-pci ]]
  [[ $(find /sys/kernel/iommu_groups/43/devices -mindepth 1 -maxdepth 1 -printf '%f\n' | sort) == $'0000:02:00.0\n0000:02:00.1' ]]
  [[ $(pct status "$CORE_VMID") == 'status: running' ]]
  [[ $(pct exec "$CORE_VMID" -- systemctl is-active ralf-model.service) == active ]]
  [[ $(pct exec "$CORE_VMID" -- systemctl is-active ralf-core.service) == active ]]
}

download_image_and_create_key() {
  workspace=$(mktemp -d /var/tmp/ralf-model-gpu-106.XXXXXX)
  chmod 0700 "$workspace"
  curl --fail --location --proto '=https' --tlsv1.2 \
    --output "$workspace/$IMAGE" \
    "https://cloud-images.ubuntu.com/releases/26.04/release/$IMAGE"
  printf '%s  %s\n' "$IMAGE_SHA256" "$workspace/$IMAGE" | sha256sum -c -

  install -d -o root -g root -m 0700 /secrets/ralf/model-vm "$SSH_DIR"
  ssh-keygen -q -t ed25519 -N '' -C ralf-model-gpu-vm-106 -f "$SSH_KEY"
  chown root:root "$SSH_KEY" "$SSH_KEY.pub"
  chmod 0600 "$SSH_KEY"
  chmod 0644 "$SSH_KEY.pub"
}

create_vm() {
  qm create "$VMID" \
    --name ralf-model-gpu --machine q35 --bios ovmf --cpu host \
    --sockets 1 --cores 8 --memory 49152 --balloon 0 --ostype l26 \
    --scsihw virtio-scsi-single --net0 virtio,bridge=vmbr0,firewall=1 \
    --agent enabled=1,fstrim_cloned_disks=1 --onboot 1 \
    --serial0 socket --vga serial0
  qm importdisk "$VMID" "$workspace/$IMAGE" local-lvm
  local imported
  imported=$(qm config "$VMID" | sed -n 's/^unused0: //p')
  [[ -n $imported ]] || die 'imported disk not found'
  qm set "$VMID" --scsi0 "$imported,discard=on,iothread=1,ssd=1"
  qm resize "$VMID" scsi0 120G
  qm set "$VMID" --ide2 local-lvm:cloudinit
  qm set "$VMID" --efidisk0 local-lvm:1,efitype=4m,pre-enrolled-keys=0
  qm set "$VMID" --boot order=scsi0 --ciuser ubuntu --sshkeys "$SSH_KEY.pub" \
    --ipconfig0 ip=10.10.90.10/16,gw=10.10.0.1 \
    --nameserver 10.10.0.1 --searchdomain otta.zone --ciupgrade 0
  qm set "$VMID" --hostpci0 02:00.0,pcie=1 --hostpci1 02:00.1,pcie=1
  qm start "$VMID"
}

wait_for_guest() {
  known_hosts=$workspace/known_hosts
  for _ in $(seq 1 90); do
    if ssh-keyscan -T 2 -t ed25519 "$GPU_ADDRESS" >"$known_hosts" 2>/dev/null &&
      ssh_guest true 2>/dev/null; then
      return
    fi
    sleep 2
  done
  die 'guest SSH did not become ready'
}

install_guest_and_driver() {
  ssh_guest 'sudo cloud-init status --wait && sudo apt-get update && sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl git jq pciutils nftables qemu-guest-agent ubuntu-drivers-common linux-headers-generic python3 python3-venv python3-pip gcc libc6-dev && sudo systemctl enable --now qemu-guest-agent.service && sudo ubuntu-drivers install --gpgpu'
  ssh_guest 'sudo systemctl reboot' || true
  sleep 10
  wait_for_guest
  ssh_guest 'nvidia-smi -L | grep -Fq "NVIDIA RTX A5000"'
  [[ $(readlink -f /sys/bus/pci/devices/0000:02:00.0/driver) == /sys/bus/pci/drivers/vfio-pci ]]
}

install_vllm() {
  ssh_guest 'sudo groupadd --system ralf-model && sudo useradd --system --gid ralf-model --home-dir /var/lib/ralf-model --shell /usr/sbin/nologin ralf-model && sudo install -d -o root -g ralf-model -m 0750 /opt/ralf-model /etc/ralf-model && sudo install -d -o ralf-model -g ralf-model -m 0750 /var/lib/ralf-model /var/lib/ralf-model/models /var/cache/ralf-model /var/cache/ralf-model/huggingface && sudo python3 -m venv /opt/ralf-model/venv && sudo /opt/ralf-model/venv/bin/pip install --disable-pip-version-check --upgrade pip setuptools wheel && sudo install -d -o root -g root -m 0700 /run/ralf-model-install && sudo /opt/ralf-model/venv/bin/pip download --only-binary=:all: --no-deps --dest /run/ralf-model-install vllm==0.25.1'
  ssh_guest "printf '%s  %s\\n' '$VLLM_SHA256' '/run/ralf-model-install/$VLLM_WHEEL' | sudo sha256sum -c -"
  ssh_guest "sudo /opt/ralf-model/venv/bin/pip install --only-binary=:all: /run/ralf-model-install/$VLLM_WHEEL && sudo /opt/ralf-model/venv/bin/pip check"
  ssh_guest 'sudo -u ralf-model env HOME=/var/lib/ralf-model CC=/usr/bin/gcc /opt/ralf-model/venv/bin/python -' <<'PY'
import os
import pathlib
import shutil
import tempfile

cache = pathlib.Path(tempfile.mkdtemp(prefix='.triton-compiler-probe-', dir='/var/cache/ralf-model'))
try:
    os.environ['TRITON_HOME'] = str(cache)
    os.environ['TRITON_CACHE_DIR'] = str(cache / 'cache')
    from triton.runtime.build import compile_module_from_src
    source = r'''
#include <Python.h>
static PyObject *probe(PyObject *self, PyObject *args) { return PyLong_FromLong(42); }
static PyMethodDef methods[] = {{"probe", (PyCFunction)probe, METH_NOARGS, NULL}, {NULL, NULL, 0, NULL}};
static struct PyModuleDef module = {PyModuleDef_HEAD_INIT, "ralf_triton_cc_probe", NULL, -1, methods};
PyMODINIT_FUNC PyInit_ralf_triton_cc_probe(void) { return PyModule_Create(&module); }
'''
    compiled = compile_module_from_src(source, 'ralf_triton_cc_probe')
    assert compiled.probe() == 42
finally:
    shutil.rmtree(cache)
PY
}

create_and_install_api_key() {
  install -d -o root -g root -m 0700 /secrets/ralf/model
  python3 - "$API_KEY" <<'PY'
import os
import secrets
import sys

value = secrets.token_urlsafe(48).encode("ascii")
if len(value) != 64:
    raise RuntimeError("unexpected API key length")
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
try:
    os.write(fd, value)
    os.fsync(fd)
finally:
    os.close(fd)
PY
  chown root:root "$API_KEY"

  python3 - "$API_KEY" <<'PY' | ssh_guest 'sudo python3 -c '\''import grp,os,sys; p="/etc/ralf-model/vllm.env"; data=b"VLLM_API_KEY="+sys.stdin.buffer.read()+b"\nVLLM_NO_USAGE_STATS=1\nDO_NOT_TRACK=1\nHF_HOME=/var/cache/ralf-model/huggingface\nHF_HUB_DISABLE_TELEMETRY=1\nVLLM_USE_FLASHINFER_SAMPLER=0\nCC=/usr/bin/gcc\n"; fd=os.open(p,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o640); os.fchown(fd,0,grp.getgrnam("ralf-model").gr_gid); os.write(fd,data); os.fsync(fd); os.close(fd)'\'''
from pathlib import Path
import sys
sys.stdout.buffer.write(Path(sys.argv[1]).read_bytes())
PY
  pct exec "$CORE_VMID" -- install -d -o root -g ralf-core -m 0750 /etc/ralf/core/secrets
  pct push "$CORE_VMID" "$API_KEY" /etc/ralf/core/secrets/model-api-key --user 0 --group 0 --perms 0640
  pct exec "$CORE_VMID" -- chown root:ralf-core /etc/ralf/core/secrets/model-api-key
}

download_model() {
  ssh_guest "sudo -u ralf-model env HF_HOME=/var/cache/ralf-model/huggingface /opt/ralf-model/venv/bin/python -c 'from huggingface_hub import snapshot_download; snapshot_download(repo_id=\"$MODEL_ID\", revision=\"$MODEL_COMMIT\", local_dir=\"/var/lib/ralf-model/models/qwen3-30b-a3b-gptq-int4/$MODEL_COMMIT\")'"
  ssh_guest "sudo -u ralf-model python3 -c 'from pathlib import Path; import hashlib; root=Path(\"/var/lib/ralf-model/models/qwen3-30b-a3b-gptq-int4/$MODEL_COMMIT\"); lines=[]; [lines.append(hashlib.sha256(p.read_bytes()).hexdigest()+\"  ./\"+str(p.relative_to(root))) for p in sorted(root.rglob(\"*\")) if p.is_file() and p.name != \"SHA256SUMS\"]; (root/\"SHA256SUMS\").write_text(\"\\n\".join(lines)+\"\\n\")'"
  ssh_guest "sudo sha256sum '/var/lib/ralf-model/models/qwen3-30b-a3b-gptq-int4/$MODEL_COMMIT/SHA256SUMS' | grep -Fq '$MODEL_MANIFEST_SHA256'"
  ssh_guest "sudo ln -s '$MODEL_COMMIT' /var/lib/ralf-model/models/qwen3-30b-a3b-gptq-int4/current"
}

deploy_core_020() {
  local core_wheel
  for _ in $(seq 1 120); do
    if ssh_guest 'sudo systemctl is-active --quiet ralf-vllm.service'; then
      break
    fi
    sleep 2
  done
  ssh_guest 'sudo systemctl is-active --quiet ralf-vllm.service'
  pct exec "$CORE_VMID" -- runuser -u ralf-core -- /opt/ralf/core/venv/bin/python - <<'PY'
from ralf_core.config import ModelConfig
from ralf_core.model_client import ModelClient
from pathlib import Path

config = ModelConfig(
    "http://10.10.90.10:8000/v1", "ralf-main", 300, 256, 0.7, 0.8,
    provider="vllm", api_key_file=Path("/etc/ralf/core/secrets/model-api-key"),
    top_k=20, min_p=0.0, thinking=False,
)
assert ModelClient(config).health()
PY

  python3 -m venv "$workspace/core-build"
  "$workspace/core-build/bin/pip" install --disable-pip-version-check --quiet --upgrade pip setuptools wheel
  "$workspace/core-build/bin/pip" wheel --disable-pip-version-check --quiet --no-deps \
    --wheel-dir "$workspace/core-wheels" "$(git rev-parse --show-toplevel)"
  core_wheel=$(find "$workspace/core-wheels" -maxdepth 1 -type f -name 'ralf_core-0.2.0-*.whl' -print -quit)
  [[ -n $core_wheel ]] || die 'RALF Core 0.2.0 wheel missing'
  pct push "$CORE_VMID" "$core_wheel" /run/ralf_core-0.2.0-py3-none-any.whl --user 0 --group 0 --perms 0600
  pct exec "$CORE_VMID" -- /opt/ralf/core/venv/bin/pip install --disable-pip-version-check \
    --no-deps /run/ralf_core-0.2.0-py3-none-any.whl
  pct exec "$CORE_VMID" -- /opt/ralf/core/venv/bin/pip check
  pct exec "$CORE_VMID" -- python3 - <<'PY'
import grp
import os
import re
import tempfile
from pathlib import Path

path = Path('/etc/ralf/core/config.toml')
fallback = path.with_name('config.cpu-fallback.toml')
source = path.read_bytes()
if fallback.exists() or fallback.is_symlink():
    raise RuntimeError('CPU fallback already exists')
gid = grp.getgrnam('ralf-core').gr_gid

def publish(target, data):
    fd, name = tempfile.mkstemp(prefix='.' + target.name + '.', dir=target.parent)
    temporary = Path(name)
    try:
        os.fchmod(fd, 0o640)
        os.fchown(fd, 0, gid)
        with os.fdopen(fd, 'wb') as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, target)
        directory = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if temporary.exists():
            temporary.unlink()

publish(fallback, source)
text = source.decode('utf-8')
match = re.search(r'(?ms)^\[model\]\n.*?(?=^\[)', text)
if match is None or len(re.findall(r'(?m)^\[model\]$', text)) != 1:
    raise RuntimeError('model section is not unique')
model = '''[model]
provider = "vllm"
base_url = "http://10.10.90.10:8000/v1"
model = "ralf-main"
api_key_file = "/etc/ralf/core/secrets/model-api-key"
timeout_seconds = 300
max_tokens = 256
temperature = 0.7
top_p = 0.8
top_k = 20
min_p = 0.0
thinking = false

'''
publish(path, (text[:match.start()] + model + text[match.end():]).encode('utf-8'))
PY
  pct exec "$CORE_VMID" -- systemctl restart ralf-core.service
  pct exec "$CORE_VMID" -- /opt/ralf/core/venv/bin/ralf status
  pct exec "$CORE_VMID" -- rm -f /run/ralf_core-0.2.0-py3-none-any.whl
}

install_firewall_and_service() {
  ssh_guest "sudo python3 -c 'from pathlib import Path; Path(\"/etc/nftables.conf\").write_text(\"flush ruleset\\ntable inet filter { chain input { type filter hook input priority 0; policy drop; iifname lo accept; ct state established,related accept; ip protocol icmp accept; ip saddr $HOST_ADDRESS tcp dport 22 accept; ip saddr $CORE_ADDRESS tcp dport 8000 accept; } chain forward { type filter hook forward priority 0; policy drop; } chain output { type filter hook output priority 0; policy accept; } }\\n\")' && sudo nft -c -f /etc/nftables.conf && sudo systemctl enable --now nftables.service"
  ssh_guest "sudo python3 -c 'from pathlib import Path; Path(\"/etc/systemd/system/ralf-vllm.service\").write_text(\"\"\"[Unit]\nDescription=RALF vLLM main model\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=simple\nUser=ralf-model\nGroup=ralf-model\nEnvironmentFile=/etc/ralf-model/vllm.env\nExecStart=/opt/ralf-model/venv/bin/vllm serve /var/lib/ralf-model/models/qwen3-30b-a3b-gptq-int4/current --served-model-name ralf-main --host 10.10.90.10 --port 8000 --max-model-len 8192 --max-num-seqs 1 --gpu-memory-utilization 0.90 --enforce-eager --generation-config vllm --disable-log-requests\nRestart=no\nTimeoutStartSec=infinity\nTimeoutStopSec=120\nUMask=0027\nNoNewPrivileges=true\nPrivateTmp=true\nPrivateDevices=false\nProtectHome=true\nProtectSystem=strict\nProtectKernelTunables=true\nProtectKernelModules=true\nProtectControlGroups=true\nRestrictSUIDSGID=true\nLockPersonality=true\nCapabilityBoundingSet=\nAmbientCapabilities=\nRestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK\nReadWritePaths=/var/lib/ralf-model /var/cache/ralf-model\n\n[Install]\nWantedBy=multi-user.target\n\"\"\")' && sudo systemd-analyze verify /etc/systemd/system/ralf-vllm.service && sudo systemctl daemon-reload && sudo systemctl enable ralf-vllm.service && sudo systemctl start ralf-vllm.service"
}

main() {
  preflight
  download_image_and_create_key
  create_vm
  wait_for_guest
  install_guest_and_driver
  install_vllm
  create_and_install_api_key
  download_model
  install_firewall_and_service
  deploy_core_020
  printf 'VMID 106 and the RALF Core 0.2.0 GPU provider are ready.\n'
}

main "$@"
