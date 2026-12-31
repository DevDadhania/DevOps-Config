#!/usr/bin/env bash
#
# kubeadm-small-node-baseline.sh
#
# Applies a conservative disk/log baseline to a kubeadm node running kubelet
# and systemd-journald:
#   - Container logs: 10Mi per file, 3 files per container
#   - Image GC: start at 75%, aim for 65%
#   - Journald: max 300M, keep 1G free, retain 14 days
#
# It discovers the kubelet config path from the running kubelet command line,
# then systemd ExecStart, then the standard kubeadm path.
#
# It does NOT set containerd storage quotas, edit application manifests,
# configure Prometheus, or delete containerd snapshots/images.
#
# Run as root, on ONE node at a time:
#   sudo bash kubeadm-small-node-baseline.sh
#
set -Eeuo pipefail

# ---------- Desired settings ----------
LOG_MAX_SIZE="10Mi"
LOG_MAX_FILES="3"
IMAGE_GC_HIGH="75"
IMAGE_GC_LOW="65"

JOURNAL_MAX_USE="300M"
JOURNAL_KEEP_FREE="1G"
JOURNAL_MAX_AGE="14day"

JOURNALD_DROPIN_DIR="/etc/systemd/journald.conf.d"
JOURNALD_DROPIN="${JOURNALD_DROPIN_DIR}/99-kubeadm-small-node-limits.conf"
STANDARD_KUBELET_CONFIG="/var/lib/kubelet/config.yaml"

# ---------- Output ----------
if [[ -t 1 ]]; then
  GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; RED=$'\033[0;31m'
  BLUE=$'\033[0;34m'; RESET=$'\033[0m'
else
  GREEN=""; YELLOW=""; RED=""; BLUE=""; RESET=""
fi

say()   { printf '%s[INFO]%s %s\n' "$BLUE" "$RESET" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$*"; }
fail()  { printf '%s[FAIL]%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }
section(){ printf '\n%s== %s ==%s\n' "$BLUE" "$*" "$RESET"; }

[[ "${EUID}" -eq 0 ]] || fail "Run with sudo: sudo bash $0"
command -v systemctl >/dev/null 2>&1 || fail "systemctl is not available."
command -v python3 >/dev/null 2>&1 || fail "python3 is required."
systemctl list-unit-files kubelet.service >/dev/null 2>&1 || \
  fail "kubelet.service was not found. This does not look like a standard kubeadm node."

NODE_NAME="$(hostname -s 2>/dev/null || hostname)"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/var/backups/kubeadm-node-baseline/${STAMP}"
install -d -m 0700 "$BACKUP_DIR"

# ---------- Discover kubelet config ----------
discover_kubelet_config() {
  local pid cmdline execstart found=""
  pid="$(pgrep -xo kubelet 2>/dev/null || true)"

  # Preferred: inspect the actual running kubelet process arguments.
  if [[ -n "$pid" && -r "/proc/${pid}/cmdline" ]]; then
    cmdline="$(tr '\0' '\n' < "/proc/${pid}/cmdline")"
    found="$(printf '%s\n' "$cmdline" | awk '
      /^--config=/ {sub(/^--config=/,""); print; exit}
      previous=="--config" {print; exit}
      {previous=$0}
    ')"
  fi

  # Fallback: inspect systemd's configured ExecStart.
  if [[ -z "$found" ]]; then
    execstart="$(systemctl show kubelet -p ExecStart --value 2>/dev/null || true)"
    found="$(printf '%s\n' "$execstart" | grep -oE -- '--config(=|[[:space:]]+)[^ ;}]+' |
      head -n1 | sed -E 's/^--config=//; s/^--config[[:space:]]+//')"
  fi

  # Standard kubeadm fallback.
  if [[ -z "$found" && -f "$STANDARD_KUBELET_CONFIG" ]]; then
    found="$STANDARD_KUBELET_CONFIG"
  fi

  [[ -n "$found" ]] || fail "Could not discover kubelet --config path. No changes made."
  [[ "$found" = /* ]] || fail "Discovered kubelet config path is not absolute: $found"
  [[ -f "$found" ]] || fail "Discovered kubelet config does not exist: $found"
  printf '%s\n' "$found"
}

section "Discovery"
say "Node: ${NODE_NAME}"
KUBELET_CONFIG="$(discover_kubelet_config)"
say "Kubelet config: ${KUBELET_CONFIG}"
say "Kubelet service: $(systemctl is-active kubelet 2>/dev/null || true)"
if systemctl list-unit-files systemd-journald.service >/dev/null 2>&1; then
  say "systemd-journald service detected."
else
  fail "systemd-journald.service was not found. No changes made."
fi

# Detect containerd root for reporting only. Do not alter containerd storage.
CONTAINERD_ROOT="/var/lib/containerd"
if [[ -r /etc/containerd/config.toml ]]; then
  configured_root="$(awk -F'"' '/^[[:space:]]*root[[:space:]]*=/ {print $2; exit}' /etc/containerd/config.toml || true)"
  [[ -n "${configured_root:-}" ]] && CONTAINERD_ROOT="$configured_root"
fi
say "Containerd storage path (detected/configured): ${CONTAINERD_ROOT}"
if [[ -d "$CONTAINERD_ROOT" ]]; then
  say "Containerd current disk usage:"
  du -sh "$CONTAINERD_ROOT" 2>/dev/null || true
else
  warn "Containerd path does not exist at ${CONTAINERD_ROOT}; not creating it."
fi

# ---------- Backups ----------
section "Backups"
cp -a "$KUBELET_CONFIG" "${BACKUP_DIR}/kubelet-config.yaml"
ok "Kubelet config backup: ${BACKUP_DIR}/kubelet-config.yaml"

if [[ -e "$JOURNALD_DROPIN" ]]; then
  cp -a "$JOURNALD_DROPIN" "${BACKUP_DIR}/journald-dropin.conf"
  ok "Existing journald drop-in backed up."
fi

# ---------- Update kubelet YAML ----------
section "Kubelet settings"
say "Applying container log rotation and image garbage-collection thresholds."

# Update only root-level YAML keys; preserve unrelated settings and comments.
# Remove duplicate occurrences of the managed root-level keys.
if ! python3 - "$KUBELET_CONFIG" "$LOG_MAX_SIZE" "$LOG_MAX_FILES" \
    "$IMAGE_GC_HIGH" "$IMAGE_GC_LOW" <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
log_size, log_files, gc_high, gc_low = sys.argv[2:]

managed = {
    "containerLogMaxSize": log_size,
    "containerLogMaxFiles": log_files,
    "imageGCHighThresholdPercent": gc_high,
    "imageGCLowThresholdPercent": gc_low,
}

original = path.read_text()
lines = original.splitlines()
seen = set()
result = []

for line in lines:
    # Only match unindented/top-level keys.
    match = re.match(r"^([A-Za-z][A-Za-z0-9]*):(?:[ \t].*)?$", line)
    if match and match.group(1) in managed:
        key = match.group(1)
        if key not in seen:
            result.append(f"{key}: {managed[key]}")
            seen.add(key)
        # Skip duplicate top-level occurrences.
        continue
    result.append(line)

for key, value in managed.items():
    if key not in seen:
        result.append(f"{key}: {value}")

updated = "\n".join(result).rstrip() + "\n"
path.write_text(updated)
PY
then
  cp -a "${BACKUP_DIR}/kubelet-config.yaml" "$KUBELET_CONFIG"
  fail "Could not update kubelet config. Original config restored."
fi

# Preserve owner/mode of kubelet config, in case it was not root:root.
chown --reference="${BACKUP_DIR}/kubelet-config.yaml" "$KUBELET_CONFIG" 2>/dev/null || true
chmod --reference="${BACKUP_DIR}/kubelet-config.yaml" "$KUBELET_CONFIG" 2>/dev/null || true
ok "Kubelet settings written:"
printf '  containerLogMaxSize: %s\n' "$LOG_MAX_SIZE"
printf '  containerLogMaxFiles: %s\n' "$LOG_MAX_FILES"
printf '  imageGCHighThresholdPercent: %s\n' "$IMAGE_GC_HIGH"
printf '  imageGCLowThresholdPercent: %s\n' "$IMAGE_GC_LOW"

# ---------- Journald ----------
section "Journald settings"
install -d -m 0755 "$JOURNALD_DROPIN_DIR"
cat > "${JOURNALD_DROPIN}.tmp" <<EOF
[Journal]
SystemMaxUse=${JOURNAL_MAX_USE}
SystemKeepFree=${JOURNAL_KEEP_FREE}
MaxRetentionSec=${JOURNAL_MAX_AGE}
EOF
chmod 0644 "${JOURNALD_DROPIN}.tmp"
chown root:root "${JOURNALD_DROPIN}.tmp"
mv -f "${JOURNALD_DROPIN}.tmp" "$JOURNALD_DROPIN"
ok "Wrote ${JOURNALD_DROPIN}"
printf '  SystemMaxUse: %s\n  SystemKeepFree: %s\n  MaxRetentionSec: %s\n' \
  "$JOURNAL_MAX_USE" "$JOURNAL_KEEP_FREE" "$JOURNAL_MAX_AGE"

# ---------- Restart services safely ----------
section "Apply changes"
say "Restarting systemd-journald..."
if systemctl restart systemd-journald && systemctl is-active --quiet systemd-journald; then
  ok "systemd-journald is active."
else
  warn "journald restart did not report healthy. Check: systemctl status systemd-journald"
fi

say "Restarting kubelet. The node may briefly show NotReady."
if systemctl restart kubelet && systemctl is-active --quiet kubelet; then
  ok "kubelet is active."
else
  warn "kubelet did not become active. Restoring previous kubelet config."
  cp -a "${BACKUP_DIR}/kubelet-config.yaml" "$KUBELET_CONFIG"
  systemctl restart kubelet || true
  fail "Kubelet settings were rolled back. Inspect: systemctl status kubelet"
fi

# ---------- Verify ----------
section "Verification"
say "Kubelet managed settings:"
grep -nE '^(containerLogMaxSize|containerLogMaxFiles|imageGCHighThresholdPercent|imageGCLowThresholdPercent):' \
  "$KUBELET_CONFIG" || true

say "Journald effective settings (drop-in):"
cat "$JOURNALD_DROPIN"

say "Journal usage before cleanup:"
journalctl --disk-usage 2>/dev/null || true

# Rotate active journals, then remove older archived journals.
say "Rotating journal files..."
journalctl --rotate || warn "Journal rotation failed."

say "Applying journal cleanup target: ${JOURNAL_MAX_USE}."
journalctl --vacuum-size="${JOURNAL_MAX_USE}" || warn "Journal vacuum failed."

say "Journal usage after cleanup:"
journalctl --disk-usage 2>/dev/null || true

say "Root filesystem:"
df -h / || true

say "Kubelet service:"
systemctl --no-pager --full status kubelet 2>/dev/null | sed -n '1,5p' || true

say "Journald service:"
systemctl --no-pager --full status systemd-journald 2>/dev/null | sed -n '1,5p' || true

section "Completed"
ok "Node-level log rotation and image-GC settings have been applied."
warn "Wait for the node to return to Ready before running this script on another node."
say "From a machine with kubectl access, verify with:"
printf '  kubectl get nodes -o wide\n'
printf '  kubectl describe node %s | grep -A8 -E "Conditions:|Allocated resources:"\n' "$NODE_NAME"
say "Backup directory: ${BACKUP_DIR}"

cat <<'EOF'

NOT INCLUDED (must be configured separately):
- Containerd hard storage quota or snapshot deletion.
- Pod/container ephemeral-storage requests and limits.
- emptyDir sizeLimit in application Pod specs.
- Prometheus TSDB retention flags.
- Database, Kafka, ClickHouse or application data retention.

Do not manually delete files from /var/lib/containerd.
EOF
