# SolrCloud 9.6.1 — Production Setup Guide

## Table of Contents

1. [Architecture Overview](#1-architecture-overview)
2. [Why `/data` and Not `/var` or `/opt`](#2-why-data-and-not-var-or-opt)
3. [User Permissions — When to Use `root` vs `solr`](#3-user-permissions--when-to-use-root-vs-solr)
4. [Prerequisites](#4-prerequisites)
5. [Directory Structure](#5-directory-structure)
6. [Setup Script — Step by Step](#6-setup-script--step-by-step)
7. [solr.in.sh — Config File Explained](#7-solrinsh--config-file-explained)
8. [Logs — What They Are and Where They Live](#8-logs--what-they-are-and-where-they-live)
9. [Post-Start Steps (Run After All 3 Nodes Are Up)](#9-post-start-steps-run-after-all-3-nodes-are-up)
10. [GCS Backup Setup](#10-gcs-backup-setup)
11. [Day-to-Day Operations](#11-day-to-day-operations)
12. [Troubleshooting](#12-troubleshooting)
13. [Full Setup Checklist](#13-full-setup-checklist)

---

## 1. Architecture Overview

This is a **3-node SolrCloud cluster** backed by a **3-node ZooKeeper ensemble**, all running on GCP VMs.

```
                        ┌─────────────────────────────┐
       Clients          │     SolrCloud Cluster        │
    (API / App)  ──────▶│                              │
                        │  solr-1  solr-2  solr-3      │
                        │  :8983   :8983   :8983        │
                        └────────────┬────────────────┘
                                     │ ZooKeeper
                                     │ (cluster coordination)
                        ┌────────────▼────────────────┐
                        │    ZooKeeper Ensemble        │
                        │  zk-1    zk-2    zk-3        │
                        │  :2181   :2181   :2181        │
                        └─────────────────────────────┘
```

### Node IP Map

| Hostname   | IP            | Role        |
|------------|---------------|-------------|
| `solr-1`   | `10.240.0.18` | Solr node 1 |
| `solr-2`   | `10.240.0.16` | Solr node 2 |
| `solr-3`   | `10.240.0.8`  | Solr node 3 |
| `solr-zk-1`| `10.240.0.20` | ZooKeeper 1 |
| `solr-zk-2`| `10.240.0.23` | ZooKeeper 2 |
| `solr-zk-3`| `10.240.0.24` | ZooKeeper 3 |

### How SolrCloud Works

- **ZooKeeper** is the brain — it stores cluster state, collection configs, shard assignments, and who the leader is. All Solr nodes talk to ZooKeeper constantly.
- **Solr nodes** store the actual search index data and handle search/index requests.
- If one Solr node goes down, the others continue serving requests (as long as replicas exist).
- If one ZooKeeper node goes down, the other two maintain quorum and the cluster keeps working.

---

## 2. Why `/data` and Not `/var` or `/opt`

This is one of the most important decisions in the setup.

### The Problem with `/var` and `/opt`

GCP VMs come with a **root disk** (e.g. 10–20 GB) that holds the operating system. `/var`, `/opt`, and `/usr` all live on this root disk.

Solr stores:
- **Search indexes** — can grow to hundreds of GB
- **Transaction logs** — written constantly during indexing
- **GC (garbage collection) logs** — written every few seconds
- **Application logs** — written constantly

If you install Solr on the root disk:
- The root disk fills up → the **entire OS crashes** (Linux cannot function with a full root disk)
- You cannot easily expand storage without rebuilding the VM
- OS operations and Solr I/O compete on the same disk, degrading both

### The Solution — Additional Disk at `/data`

Each GCP VM has a **separate 40 GB additional disk** attached and mounted at `/data`. This disk:
- Is completely **independent** from the OS disk
- Can be **expanded or snapshotted** in GCP without touching the OS
- If Solr fills it up, the **OS is unaffected**
- Provides **dedicated I/O** — OS reads/writes don't compete with Solr's heavy disk usage

### What Lives Where

| Path | Disk | What's stored |
|------|------|---------------|
| `/data/solr` | Additional disk (`/dev/sdb`) | Solr binaries and server files |
| `/data/solr-home` | Additional disk | Solr indexes, collection data, config |
| `/data/solr-logs` | Additional disk | Application logs, GC logs |
| `/data/solr-run` | Additional disk | PID file (tracks running Solr process) |
| `/etc/default/solr.in.sh` | Root disk | Environment config (tiny file, fine on root) |
| `/etc/init.d/solr` | Root disk | Service init script (created by installer) |

> **Rule of thumb:** Anything that can grow large (indexes, logs) goes on `/data`. Tiny config files can stay on the root disk.

---

## 3. User Permissions — When to Use `root` vs `solr`

### The `solr` System User

When Solr is installed, the installer creates a **system user** called `solr`:
- It has **no password** and **no login shell** — it cannot log in interactively
- It exists purely to run the Solr process
- It owns all directories under `/data` where Solr reads/writes data
- This follows the **principle of least privilege** — Solr can only touch its own files, not OS files

### When to Use `root` (via `sudo`)

Use root for anything that affects the **operating system**:

| Task | Why root is needed |
|------|--------------------|
| `./setup_solr.sh` | Installs packages, modifies `/etc` files, creates system dirs |
| `systemctl start/stop/restart solr` | Controls system services |
| `apt-get install` | Installs OS packages |
| Editing `/etc/hosts`, `/etc/sysctl.conf` | System config files |
| Editing `/etc/default/solr.in.sh` | System config file (root-owned) |

### When to Use `solr` (via `sudo -u solr`)

Use the `solr` user for anything that **writes into Solr's home directory**:

| Task | Why `solr` user is needed |
|------|---------------------------|
| `solr auth enable` | Writes `basicAuth.conf` into `/data/solr-home/data/` — owned by `solr` |
| `solr zk` commands | Writes config to ZooKeeper as the Solr identity |
| `solr create_collection` | Creates collection directories in Solr home |

**Critical example — why this matters:**

```bash
# WRONG — run as root
sudo /data/solr/bin/solr auth enable ...
# Result: basicAuth.conf is created as root:root
# Solr (running as 'solr') cannot read it → Solr fails to start

# CORRECT — run as solr user
sudo -u solr /data/solr/bin/solr auth enable ...
# Result: basicAuth.conf is created as solr:solr
# Solr can read it → works correctly
```

### Quick Reference

```
You (human) → sudo → root       → system-level tasks
You (human) → sudo -u solr → solr user → Solr data/config tasks
systemd → solr user → Solr process (automatic, no action needed)
```

---

## 4. Prerequisites

Before running the setup script, ensure:

- [ ] GCP VM is created with hostname `solr-1`, `solr-2`, or `solr-3`
- [ ] Additional disk (`/dev/sdb`, 40 GB) is **attached, formatted, and mounted at `/data`**
- [ ] ZooKeeper cluster (`solr-zk-1`, `solr-zk-2`, `solr-zk-3`) is **already running**
- [ ] GCP firewall rules allow:
  - Port `8983/tcp` between Solr nodes and from application servers
  - Port `2181/tcp` from Solr nodes to ZooKeeper nodes

### How to Format and Mount the Additional Disk (one-time, before running the script)

```bash
# Check that /dev/sdb exists and is unformatted
lsblk

# Format with XFS filesystem (better performance for large files than ext4)
sudo mkfs.xfs /dev/sdb

# Create the mount point
sudo mkdir -p /data

# Mount it temporarily
sudo mount /dev/sdb /data

# Get the UUID of the disk (stable identifier — survives reboots unlike /dev/sdb)
sudo blkid /dev/sdb
# Example output: /dev/sdb: UUID="abc123-..." TYPE="xfs"

# Add to /etc/fstab so it auto-mounts on every reboot
# Replace <UUID> with the actual UUID from blkid output
echo 'UUID=<UUID>  /data  xfs  defaults,nofail  0  2' | sudo tee -a /etc/fstab

# Test fstab is correct (mounts everything in fstab without rebooting)
sudo mount -a

# Verify
df -h | grep /data
# Should show: /dev/sdb  40G  ...  /data
```

> **Why `nofail` in fstab?** If the disk has an issue at boot, `nofail` allows the VM to boot anyway instead of getting stuck. Important for cloud VMs where you may need SSH access to fix things.

> **Why UUID instead of `/dev/sdb`?** Device names like `/dev/sdb` can change between reboots if disk order changes. UUIDs are permanent identifiers tied to the filesystem itself.

---

## 5. Directory Structure

After the setup script runs, this is what `/data` looks like:

```
/data/
├── solr                    → symlink to /data/solr-9.6.1  (use this path always)
├── solr-9.6.1/             Solr binaries (the actual install)
│   ├── bin/
│   │   ├── solr            Main Solr CLI (start, stop, auth, zk commands)
│   │   └── install_solr_service.sh
│   ├── server/
│   │   ├── solr/
│   │   │   └── solr.xml    GCS backup repository config lives here
│   │   └── etc/
│   │       └── security.policy   JVM security — GCS credentials permission
│   └── ...
├── solr-home/              Solr's working directory (data + config)
│   ├── data/               Solr's SOLR_HOME — collections, indexes, security config
│   │   ├── basicAuth.conf  BasicAuth credentials (written by 'solr auth enable')
│   │   └── <collection>/   One directory per Solr collection/core
│   ├── log4j2.xml          Logging configuration
│   └── gcs-credentials/    GCP service account key for GCS backups
│       └── service-account-key.json
├── solr-logs/              All log files
│   ├── solr.log            Main Solr application log
│   ├── solr_gc.log         Java GC (garbage collection) log
│   └── solr_oom.hprof      Heap dump (only created if Solr runs out of memory)
└── solr-run/               
    └── solr-8983.pid       PID file — contains the process ID of running Solr
```

---

## 6. Setup Script — Step by Step

The script `setup_solr.sh` is **idempotent** — safe to run multiple times. If a step is already done, it skips it with a warning instead of failing or duplicating.

Run it as:
```bash
chmod +x setup_solr.sh
sudo ./setup_solr.sh
```

---

### Step 1 — Node Auto-Detection

```bash
declare -A NODE_IP_MAP=(
  ["10.240.0.18"]="solr-1"
  ["10.240.0.16"]="solr-2"
  ["10.240.0.8"]="solr-3"
)
```

The script reads the machine's network interfaces and matches the IP against the map above. This means you run the **exact same script on all 3 VMs** without editing anything. It sets:
- `MY_IP` — this VM's IP
- `SOLR_NODE_NAME` — e.g. `solr-1`

If the IP doesn't match any known node, the script **aborts immediately**.

---

### Step 2 — Configuration Variables

All paths are defined once at the top. Everything points to `/data`:

```bash
DATA_DISK="/data"
SOLR_INSTALL_DIR="/data"          # binaries go here → /data/solr
SOLR_HOME_DIR="/data/solr-home"   # data + config
SOLR_LOGS_DIR="/data/solr-logs"   # logs
SOLR_PID_DIR="/data/solr-run"     # PID file
ZK_HOST="solr-zk-1:2181,solr-zk-2:2181,solr-zk-3:2181/solr"
```

The `/solr` at the end of `ZK_HOST` is a **ZooKeeper chroot** — it means all Solr data in ZooKeeper is stored under the `/solr` path, keeping it separate from other applications that might use the same ZooKeeper cluster.

---

### Step 3 — Verify Disk is Mounted

```bash
mountpoint -q "/data" || die "Mount your disk first"
```

Checks that `/data` is actually a mounted disk, not just an empty directory on the root disk. If you forgot to mount it, the script stops here — **preventing the entire Solr installation from going onto the root disk**.

---

### Step 4 — `/etc/hosts` Configuration

```
10.240.0.18  solr-1
10.240.0.16  solr-2
10.240.0.8   solr-3
10.240.0.20  solr-zk-1
10.240.0.23  solr-zk-2
10.240.0.24  solr-zk-3
```

Adds all 6 nodes so each VM can resolve hostnames to IPs without relying on external DNS.

**Why this matters:** Solr registers itself in ZooKeeper using the `SOLR_HOST` value. Other Solr nodes and clients use this to find it. If hostnames don't resolve, nodes can't talk to each other.

---

### Step 5 — Disable Swap

```bash
swapoff -a
sed -i '/\sswap\s/s/^/#/' /etc/fstab
```

**Swap** is a Linux feature that uses disk space as emergency overflow RAM. This is catastrophic for Java applications like Solr:
- When Java's garbage collector runs, it needs to access all of heap memory
- If part of the heap has been swapped to disk, the GC pause can go from milliseconds to **tens of seconds**
- During a GC pause, Solr stops responding to all requests
- ZooKeeper may consider Solr dead and trigger unnecessary leader re-elections

The first command disables swap immediately. The second comments it out in `/etc/fstab` so it stays disabled after reboot.

---

### Step 6 — Kernel Parameters (`sysctl`)

```bash
vm.swappiness=1           # Use swap only as absolute last resort (0 = never, 60 = default)
vm.max_map_count=262144   # Max memory-mapped file regions per process
net.core.somaxconn=65535  # Max queued incoming TCP connections
net.ipv4.tcp_keepalive_*  # Keep connections to ZooKeeper alive
net.ipv4.tcp_fin_timeout=30  # Clean up dead connections faster
```

**Why `vm.max_map_count`?** Solr uses memory-mapped files (mmap) to read its index files directly from disk into memory — this is much faster than regular file reads. Each shard/segment needs multiple mmap regions. The default Linux limit (65530) is too low for a heavily used Solr. Setting it to 262144 prevents Solr from crashing with "Too many open files" errors.

---

### Step 7 — System Limits (`ulimits`)

```bash
*     soft nofile 65536   # Max open file descriptors for all users
*     hard nofile 65536
solr  soft nofile 65536   # Specifically for the solr user
```

By default, Linux allows each process to open ~1024 files simultaneously. Solr opens:
- Index files (one per segment per shard)
- Network connections (one per Solr-to-Solr and Solr-to-ZK connection)
- Log files
- Config files

A production Solr can easily need 10,000+ open files at once. Raising this to 65,536 prevents `Too many open files` errors that would crash Solr.

The PAM session module patch ensures these limits also apply when Solr is started by **systemd** (not just interactive shell sessions).

---

### Step 8 — Install Java 17

```bash
apt-get install -y openjdk-17-jdk
```

Solr 9.x requires Java 11 or higher. Java 17 is the current LTS (Long Term Support) version — stable, well-tested, and supported until 2029.

`JAVA_HOME` is written to `/etc/environment` so it's available system-wide, for all users, and at boot time.

---

### Step 9 — Create Directories

```bash
mkdir -p /data/solr-home /data/solr-logs /data/solr-run
```

Creates the working directories on the additional disk before the installer runs. The installer expects these to exist.

---

### Step 10 — Download and Verify Solr

```bash
wget https://archive.apache.org/dist/solr/solr/9.6.1/solr-9.6.1.tgz
wget https://archive.apache.org/dist/solr/solr/9.6.1/solr-9.6.1.tgz.sha512
# Compare hashes — abort if they don't match
```

Downloads from the official Apache archive. The SHA-512 checksum file is also downloaded and compared against the actual file. This ensures:
- The download wasn't corrupted over the network
- The file hasn't been tampered with (supply chain security)

If checksums don't match, the script **aborts** — it never installs a potentially bad binary.

---

### Step 11 — Install Solr

```bash
bash install_solr_service.sh solr-9.6.1.tgz \
  -i /data          # install binaries at /data (NOT /opt)
  -d /data/solr-home  # Solr home at /data/solr-home (NOT /var/solr)
  -u solr           # run as 'solr' user
  -s solr           # service name = 'solr'
  -p 8983           # port
  -n                # do NOT auto-start after install
```

This runs Solr's official installer script. Key flags:
- `-i /data` — installs to additional disk, not `/opt` on root disk
- `-d /data/solr-home` — data directory on additional disk, not `/var/solr` on root disk
- `-n` — skips auto-start so you can configure everything before first launch

The installer also creates the `solr` system user and the `/etc/init.d/solr` service script.

After installation, a symlink is created:
```
/data/solr  →  /data/solr-9.6.1
```
Always use `/data/solr/bin/solr` in commands. If you upgrade Solr later, you only update the symlink — all commands keep working.

---

### Step 12 — Write `solr.in.sh`

This is the main Solr configuration file. The script writes it automatically. See [Section 7](#7-solrinsh--config-file-explained) for a detailed explanation of every setting.

---

### Step 13 — Fix Ownership and Permissions

```bash
chown -R solr:solr /data/solr-home /data/solr-logs /data/solr-run
chown -R solr:solr /data/solr
chmod 750 /data/solr-home /data/solr-logs /data/solr-run
chmod 640 /etc/default/solr.in.sh
```

- `chown -R solr:solr` — makes the `solr` user own everything under `/data` so the Solr process can read and write its own files
- `chmod 750` — owner (solr) can read/write/execute, group can read/execute, others have no access
- `chmod 640` on `solr.in.sh` — root can read/write, solr group can read, others have no access (protects credentials stored in the config)

---

### Step 14 — Logrotate

```bash
/data/solr-logs/*.log {
    daily          # rotate every day
    rotate 14      # keep 14 days of logs
    compress       # gzip old logs to save disk space
    delaycompress  # don't compress the most recent rotated log (still might be written to)
    copytruncate   # copy then truncate instead of moving (Solr keeps the file handle open)
    dateext        # add date to rotated filename: solr.log-20260428
}
```

Without logrotate, `solr.log` would grow indefinitely and eventually fill the disk. `copytruncate` is important — Solr holds the log file open, so we can't just move it. Instead we copy it and truncate the original to zero bytes.

---

### Step 15 — Enable Service

```bash
systemctl daemon-reload
systemctl enable solr
```

Registers Solr with systemd so it **automatically starts on every reboot**. Does **not** start Solr yet — you do that manually after running the script on all 3 VMs.

---

## 7. `solr.in.sh` — Config File Explained

Location: `/etc/default/solr.in.sh`

This file is sourced (read) by the Solr startup script every time Solr starts. Think of it as Solr's environment variables file.

```bash
# ── PATHS ─────────────────────────────────────────────────────────────────────

SOLR_PID_DIR="/data/solr-run"
# Where Solr writes its PID file (solr-8983.pid).
# The PID file contains the process ID of the running Solr JVM.
# Used by 'systemctl stop solr' to know which process to kill.
# On /data so it's on the additional disk.

SOLR_HOME="/data/solr-home/data"
# Solr's working directory — where it stores:
#   - Collection data and indexes
#   - basicAuth.conf (authentication config)
#   - solr.xml (if not using server/solr/solr.xml)
# This is the path the 'solr auth enable' command writes basicAuth.conf to.
# CRITICAL: This must match where 'auth enable' writes its files.

LOG4J_PROPS="/data/solr-home/log4j2.xml"
# Path to the Log4J logging configuration file.
# Controls log levels, appenders, rolling policy.
# Copied from the Solr install by the installer.

SOLR_LOGS_DIR="/data/solr-logs"
# Directory where all log files are written:
#   solr.log         — main application log
#   solr_gc.log      — Java GC log (from JVM flags)
#   solr_oom.hprof   — heap dump if Solr crashes with OutOfMemoryError

# ── NETWORK ───────────────────────────────────────────────────────────────────

SOLR_PORT="8983"
# The port Solr listens on. Default and standard. Open this in GCP firewall.

SOLR_HOST="10.240.0.18"
# THIS IS DIFFERENT ON EACH NODE (10.240.0.16 on solr-2, 10.240.0.8 on solr-3)
# This is the IP address Solr advertises to ZooKeeper and other nodes.
# Other Solr nodes and clients use this to reach this node.
# Must be the private IP that is reachable within the GCP VPC.
# The setup script sets this automatically by detecting the machine's IP.

SOLR_JETTY_HOST="0.0.0.0"
# The network interface Solr's web server (Jetty) binds to.
# 0.0.0.0 means "listen on ALL network interfaces".
# Required in GCP because the internal NIC is not 127.0.0.1.
# Without this, Solr only listens on localhost and other nodes can't reach it.

# ── ZOOKEEPER ─────────────────────────────────────────────────────────────────

ZK_HOST="solr-zk-1:2181,solr-zk-2:2181,solr-zk-3:2181/solr"
# ZooKeeper connection string. Solr connects to all 3 ZK nodes.
# If one ZK node is down, Solr tries the others.
# '/solr' at the end is the chroot — all Solr data in ZK is stored
# under the /solr znode, keeping it isolated from other ZK users.

ZK_CREATE_CHROOT="true"
# If the /solr chroot doesn't exist in ZooKeeper yet, create it automatically.
# Only needed on first startup. Safe to leave as true always.

# ── HEAP / MEMORY ─────────────────────────────────────────────────────────────

SOLR_HEAP="4g"
# Java heap size — the memory Solr uses for in-memory operations.
# Set to 50% of total RAM (4g on 8 GB VMs).
# Rule: -Xms and -Xmx are equal to prevent heap resizing pauses.
# Don't set above 32g — JVM compressed pointer optimisation breaks above this.
# Don't give Solr ALL the RAM — the OS and off-heap (mmap) also need memory.

# ── JVM OPTIONS ───────────────────────────────────────────────────────────────

SOLR_OPTS="$SOLR_OPTS \
  -Dsolr.autoSoftCommit.maxTime=3000 \
  # Soft commit every 3 seconds — makes new documents searchable within 3s
  # without the overhead of a full hard commit (which flushes to disk)

  -Dsolr.http1 \
  # Use HTTP/1.1 instead of HTTP/2 for inter-node communication
  # More compatible and predictable in production environments

  -XX:+UseG1GC \
  # Use G1 (Garbage First) garbage collector
  # Better than the default for large heaps and latency-sensitive workloads

  -XX:MaxGCPauseMillis=250 \
  # Target maximum GC pause time of 250ms
  # G1GC will tune itself to try to stay under this

  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/data/solr-logs/solr_oom.hprof \
  # If Solr crashes with OutOfMemoryError, dump the heap to a file
  # The .hprof file can be analysed with tools like Eclipse MAT or VisualVM
  # to understand what was consuming all the memory

  -Xlog:gc*:file=/data/solr-logs/solr_gc.log:time,uptime:filecount=9,filesize=20m \
  # Write detailed GC logs to solr_gc.log
  # Keeps 9 files × 20 MB = max 180 MB of GC history
  # Used for diagnosing performance problems and memory pressure

  -Dcom.sun.jndi.rmi.object.trustURLCodebase=false \
  -Dcom.sun.jndi.cosnaming.object.trustURLCodebase=false"
  # Security hardening — prevents Log4Shell-style remote code execution attacks
  # via JNDI lookups. Always set these in production.

# ── MODULES ───────────────────────────────────────────────────────────────────

SOLR_MODULES=gcs-repository
# Loads the GCS (Google Cloud Storage) backup module on startup.
# Required for backup/restore operations to GCS buckets.
# Without this, 'gcs-repository' backup type is not available.

# ── AUTHENTICATION ────────────────────────────────────────────────────────────

SOLR_AUTH_TYPE="basic"
# Tells Solr to use BasicAuth (username/password) for all requests.

SOLR_AUTHENTICATION_OPTS="-Dsolr.httpclient.config=/data/solr-home/data/basicAuth.conf"
# Path to basicAuth.conf — contains the hashed credentials.
# This file is created by running: sudo -u solr /data/solr/bin/solr auth enable
# MUST match the actual SOLR_HOME path (/data/solr-home/data/).
# If this path is wrong, Solr starts but immediately fails all authenticated requests.
```

---

## 8. Logs — What They Are and Where They Live

All logs are in `/data/solr-logs/`.

### `solr.log` — Main Application Log

The most important log. Contains:
- Startup and shutdown messages
- Collection creation/deletion
- Query errors
- ZooKeeper connection events
- Shard leader elections
- Any errors or exceptions

```bash
# Watch live
tail -f /data/solr-logs/solr.log

# Find errors
grep -i "error\|exception\|warn" /data/solr-logs/solr.log | tail -50

# Check startup
grep "Started Solr" /data/solr-logs/solr.log
```

### `solr_gc.log` — Java Garbage Collection Log

Records every GC event with timing. Used to diagnose:
- **Long GC pauses** causing Solr to be slow or unresponsive
- **Memory pressure** — if GC runs too frequently, heap is too small
- **Memory leaks** — if heap usage keeps growing

```bash
# Check if GC pauses are happening (look for long pause times)
grep "Pause" /data/solr-logs/solr_gc.log | tail -20
```

### `solr_oom.hprof` — Out of Memory Heap Dump

Only created if Solr crashes with `OutOfMemoryError`. This is a snapshot of everything in memory at the moment of the crash. Large file (equal to heap size — e.g. 4 GB).

```bash
# Check if one exists
ls -lh /data/solr-logs/solr_oom.hprof
```

### Log Rotation

Managed by logrotate (`/etc/logrotate.d/solr`):
- Runs **daily**
- Keeps **14 days** of history
- Old logs are **gzip compressed** automatically
- Named with dates: `solr.log-20260428.gz`

---

## 9. Post-Start Steps (Run After All 3 Nodes Are Up)

After `setup_solr.sh` completes on all 3 VMs:

### Start Solr (on each VM)

```bash
sudo systemctl start solr
sudo systemctl status solr
```

Expected output includes:
```
Active: active (running)
...
Started Solr server on port 8983 (pid=XXXX). Happy searching!
```

### Verify All 3 Nodes Are in the Cluster

```bash
curl -s "http://10.240.0.18:8983/solr/admin/collections?action=CLUSTERSTATUS" \
  | python3 -m json.tool | grep -A5 "live_nodes"
```

Should show all 3 nodes listed as live.

### Enable BasicAuth (run ONCE on ONE node only)

BasicAuth config is stored in ZooKeeper — so running it on one node applies it to all 3 automatically.

```bash
sudo -u solr /data/solr/bin/solr auth enable \
  -type basicAuth \
  -credentials admin:SolrRocks \
  -blockUnknown true \
  -z solr-zk-1:2181,solr-zk-2:2181,solr-zk-3:2181/solr
```

- `-credentials admin:SolrRocks` — sets the admin username and password
- `-blockUnknown true` — rejects all unauthenticated requests with 401
- This writes `basicAuth.conf` to `/data/solr-home/data/basicAuth.conf`

Verify it worked:
```bash
# Without credentials — should return 401
curl -s -o /dev/null -w "%{http_code}" \
  "http://10.240.0.18:8983/solr/admin/collections?action=CLUSTERSTATUS"
# Expected: 401

# With credentials — should return 200
curl -s -o /dev/null -w "%{http_code}" \
  -u admin:SolrRocks \
  "http://10.240.0.18:8983/solr/admin/collections?action=CLUSTERSTATUS"
# Expected: 200
```

---

## 10. GCS Backup Setup

This must be done on **all 3 nodes** after Solr is running.

### Step 1 — Create Credentials Directory

```bash
sudo mkdir -p /data/solr-home/gcs-credentials
sudo chown -R solr:solr /data/solr-home/gcs-credentials
sudo chmod 700 /data/solr-home/gcs-credentials
```

### Step 2 — Copy Service Account Key

Get the GCP service account JSON key file that has access to the `experro-solr-backup` GCS bucket and copy it to each VM:

```bash
sudo cp /path/to/service-account-key.json \
  /data/solr-home/gcs-credentials/service-account-key.json
sudo chown solr:solr /data/solr-home/gcs-credentials/service-account-key.json
sudo chmod 600 /data/solr-home/gcs-credentials/service-account-key.json
```

`chmod 600` — only the `solr` user can read this file. No one else. Protects the GCP credentials.

### Step 3 — Configure `solr.xml`

Edit `/data/solr/server/solr/solr.xml` and add the backup repository inside the `<solr>` tag:

```xml
<backup>
  <repository name="gcs-backups-1" class="org.apache.solr.gcs.GCSBackupRepository">
    <str name="gcsBucket">experro-solr-backup</str>
    <str name="gcsCredentialPath">/data/solr-home/gcs-credentials/service-account-key.json</str>
  </repository>
</backup>
```

### Step 4 — Update `security.policy`

Edit `/data/solr/server/etc/security.policy` and add at the end:

```
grant {
  permission java.io.FilePermission "/data/solr-home/gcs-credentials/-", "read";
};
```

This grants the Solr JVM permission to read files from the credentials directory. The JVM security manager blocks file access by default — this is an explicit allow.

### Step 5 — Restart Solr

```bash
sudo systemctl restart solr
```

---

## 11. Day-to-Day Operations

### Start / Stop / Restart

```bash
sudo systemctl start solr
sudo systemctl stop solr
sudo systemctl restart solr
sudo systemctl status solr
```

### Check if Solr is Responding

```bash
curl -u admin:SolrRocks "http://localhost:8983/solr/admin/ping"
```

### View Live Logs

```bash
# Application log
tail -f /data/solr-logs/solr.log

# systemd journal (useful for startup failures)
journalctl -u solr -f

# Last 100 lines
journalctl -u solr -n 100 --no-pager
```

### Check Cluster Status

```bash
curl -u admin:SolrRocks \
  "http://10.240.0.18:8983/solr/admin/collections?action=CLUSTERSTATUS" \
  | python3 -m json.tool
```

### Check ZooKeeper Health

```bash
echo "stat" | nc solr-zk-1 2181
echo "mntr" | nc solr-zk-1 2181 | grep zk_server_state
# Should show: zk_server_state leader (on one node) or follower (on others)
```

### Disk Usage

```bash
df -h /data
du -sh /data/solr-home/data/*    # space per collection
du -sh /data/solr-logs/*         # space per log file
```

---

## 12. Troubleshooting

### Solr won't start after reboot

```bash
# Check if disk is mounted
df -h | grep /data

# If not mounted
sudo mount /dev/sdb /data
sudo systemctl start solr
```

If this keeps happening, check `/etc/fstab` has the correct UUID entry for `/data`.

### Solr starts but returns errors

```bash
# Check recent errors in the log
grep -i "error\|exception" /data/solr-logs/solr.log | tail -30

# Check startup specifically
journalctl -u solr -n 50 --no-pager
```

### `401 Unauthorized` on all requests

`basicAuth.conf` path in `solr.in.sh` is wrong or file doesn't exist:
```bash
# Check the file exists
ls -la /data/solr-home/data/basicAuth.conf

# Check the path in solr.in.sh matches
grep "basicAuth" /etc/default/solr.in.sh
```

### `Too many open files` error

```bash
# Check current limits for the solr process
cat /proc/$(cat /data/solr-run/solr-8983.pid)/limits | grep "open files"

# If limits are still low, verify pam_limits.so is in PAM config
grep pam_limits /etc/pam.d/common-session
```

### Solr can't connect to ZooKeeper

```bash
# Test ZK connectivity from the Solr VM
echo "ruok" | nc solr-zk-1 2181   # should return 'imok'
echo "ruok" | nc solr-zk-2 2181
echo "ruok" | nc solr-zk-3 2181

# Check /etc/hosts has ZK entries
grep solr-zk /etc/hosts
```

---

## 13. Full Setup Checklist

### On All 3 Solr VMs

- [ ] Additional disk formatted as XFS and mounted at `/data`
- [ ] UUID-based fstab entry added for `/data` (persistent mount)
- [ ] `setup_solr.sh` executed successfully: `sudo ./setup_solr.sh`
- [ ] Solr started: `sudo systemctl start solr`
- [ ] Solr service enabled for boot: `sudo systemctl enable solr`
- [ ] Solr responding: `curl http://<ip>:8983/solr/admin/ping`

### On ONE Solr VM (post-start, applies cluster-wide)

- [ ] BasicAuth enabled: `sudo -u solr /data/solr/bin/solr auth enable ...`
- [ ] Unauthenticated request returns 401
- [ ] Authenticated request returns 200

### On All 3 Solr VMs (GCS backup)

- [ ] `/data/solr-home/gcs-credentials/` created with `solr:solr` ownership
- [ ] `service-account-key.json` placed with `chmod 600`
- [ ] `solr.xml` updated with GCS repository block
- [ ] `security.policy` updated with credentials read permission
- [ ] Solr restarted after `solr.xml` and `security.policy` changes

### Verification

- [ ] All 3 nodes visible in cluster status
- [ ] ZooKeeper shows all 3 Solr nodes as live
- [ ] Solr Admin UI accessible: `http://<ip>:8983/solr`
- [ ] GCS backup test successful
