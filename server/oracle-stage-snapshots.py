#!/usr/bin/env python3
"""Create atomic online hot snapshots and sanitized system metadata for Oracle backup."""

from __future__ import annotations

import datetime as dt
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path
from typing import Any

STAGING_ROOT = Path("/var/lib/oracle-backup/staging")
SQLITE_ROOTS = [
    Path("/opt/web-suite/data"),
    Path("/opt/token-monitor-hub/portal-data"),
    Path("/opt/ac-hub/data"),
    Path("/opt/ac-server-manager"),
    Path("/opt/3x-ui/db"),
    Path("/opt/1panel/db"),
    Path("/opt/dot-box/data"),
    Path("/opt/muse-box/data"),
]
SKIP_PREFIXES = [
    Path("/opt/web-suite/backups"),
    Path("/opt/token-monitor-hub/portal-data/backups"),
    Path("/opt/web-suite/data/stirling-pdf/configs/backup"),
]
SQLITE_MAGIC = b"SQLite format 3\x00"
SQLITE_SUFFIXES = {".db", ".sqlite", ".sqlite3"}
TOKEN_MONITOR_DAILY_BACKUP = Path("/opt/token-monitor-hub/daily-backup.sh")
REDIS_DATA_DIR = Path("/opt/sub2api/data/redis")
VENV_PIP = Path("/opt/oci-amd-watcher/venv/bin/pip")


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat()


def log(msg: str) -> None:
    print(f"[{utc_now()}] [stage] {msg}", flush=True)


def run_cmd(cmd: list[str], *, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, check=check, text=True, capture_output=True)


def is_skipped_path(path: Path) -> bool:
    for prefix in SKIP_PREFIXES:
        try:
            path.relative_to(prefix)
            return True
        except ValueError:
            continue
    return False


def is_sqlite_file(path: Path) -> bool:
    try:
        with path.open("rb") as fh:
            return fh.read(16) == SQLITE_MAGIC
    except OSError:
        return False


def recreate_staging_dirs() -> dict[str, Path]:
    if STAGING_ROOT.exists():
        shutil.rmtree(STAGING_ROOT)
    dirs = {}
    for name in ("sqlite", "postgres", "redis", "system"):
        p = STAGING_ROOT / name
        p.mkdir(parents=True, exist_ok=True)
        os.chmod(p, 0o700)
        dirs[name] = p
    os.chmod(STAGING_ROOT, 0o700)
    return dirs


def run_token_monitor_backup() -> dict[str, Any]:
    if not TOKEN_MONITOR_DAILY_BACKUP.is_file():
        return {"ran": False, "reason": "script_missing"}
    log("Running /opt/token-monitor-hub/daily-backup.sh")
    proc = run_cmd([str(TOKEN_MONITOR_DAILY_BACKUP)], check=False)
    if proc.returncode != 0:
        raise RuntimeError(
            f"token-monitor daily-backup.sh failed (rc={proc.returncode}): {proc.stderr.strip()}"
        )
    return {"ran": True, "rc": proc.returncode}


def discover_db_candidates() -> list[Path]:
    found: set[Path] = set()
    for root in SQLITE_ROOTS:
        if not root.exists():
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dp = Path(dirpath)
            if is_skipped_path(dp):
                dirnames[:] = []
                continue
            dirnames[:] = [d for d in dirnames if not is_skipped_path(dp / d)]
            for fname in filenames:
                fp = dp / fname
                if fp.is_symlink() or not fp.is_file():
                    continue
                if fp.suffix.lower() in SQLITE_SUFFIXES:
                    found.add(fp)
    return sorted(found)


def snapshot_sqlite_file(src_path: Path, dst_path: Path) -> str:
    dst_path.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(dst_path.parent, 0o700)

    # First try read-only URI so live non-root services never get root-owned sidecar files.
    quoted = urllib.parse.quote(str(src_path), safe="/")
    ro_uri = f"file:{quoted}?mode=ro"
    method = "online_ro_backup"
    try:
        src_conn = sqlite3.connect(ro_uri, uri=True, timeout=30.0)
        try:
            dst_conn = sqlite3.connect(str(dst_path))
            try:
                src_conn.backup(dst_conn)
            finally:
                dst_conn.close()
        finally:
            src_conn.close()
    except sqlite3.OperationalError:
        # Fallback: copy DB + WAL/SHM sidecars into a temp dir and run backup from there.
        # This still avoids writing anything inside the live /opt directory.
        method = "temp_copy_backup"
        if dst_path.exists():
            dst_path.unlink()
        with tempfile.TemporaryDirectory(prefix="sqlite-stage-", dir=str(STAGING_ROOT)) as td:
            tmp_db = Path(td) / src_path.name
            shutil.copy2(src_path, tmp_db)
            for ext in ("-wal", "-shm"):
                sidecar = Path(str(src_path) + ext)
                if sidecar.is_file():
                    shutil.copy2(sidecar, Path(str(tmp_db) + ext))
            src_conn = sqlite3.connect(str(tmp_db), timeout=30.0)
            try:
                dst_conn = sqlite3.connect(str(dst_path))
                try:
                    src_conn.backup(dst_conn)
                finally:
                    dst_conn.close()
            finally:
                src_conn.close()

    os.chmod(dst_path, 0o600)

    # Verify snapshot integrity strictly.
    dst_quoted = urllib.parse.quote(str(dst_path), safe="/")
    chk_conn = sqlite3.connect(f"file:{dst_quoted}?mode=ro", uri=True)
    try:
        rows = chk_conn.execute("PRAGMA integrity_check;").fetchall()
    finally:
        chk_conn.close()
    if rows != [("ok",)]:
        raise RuntimeError(f"SQLite integrity_check failed for {src_path}: {rows}")
    return method


def snapshot_all_sqlite(sqlite_dir: Path) -> tuple[list[dict[str, Any]], list[dict[str, str]]]:
    candidates = discover_db_candidates()
    results: list[dict[str, Any]] = []
    skipped: list[dict[str, str]] = []
    for src in candidates:
        if not is_sqlite_file(src):
            skipped.append({"path": str(src), "reason": "non_sqlite_magic"})
            log(f"Skipping non-SQLite DB file: {src}")
            continue
        rel = src.relative_to("/opt")
        dst = sqlite_dir / rel
        method = snapshot_sqlite_file(src, dst)
        size = dst.stat().st_size
        results.append(
            {
                "source": str(src),
                "snapshot": str(dst),
                "bytes": size,
                "method": method,
                "integrity": "ok",
            }
        )
        log(f"SQLite OK ({method}, {size} B): {src}")
    return results, skipped


def dump_postgres(pg_dir: Path) -> dict[str, Any]:
    out_file = pg_dir / "sub2api_pgdumpall.sql.zst"
    log("Dumping sub2api-postgres via pg_dumpall | zstd -T0 -9")
    pg_proc = subprocess.Popen(
        ["docker", "exec", "sub2api-postgres", "pg_dumpall", "-U", "sub2api"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert pg_proc.stdout is not None
    zstd_proc = subprocess.Popen(
        ["zstd", "-T0", "-9", "-q", "-f", "-o", str(out_file)],
        stdin=pg_proc.stdout,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    pg_proc.stdout.close()
    _, zstd_err = zstd_proc.communicate()
    _, pg_err = pg_proc.communicate()
    if pg_proc.returncode != 0:
        raise RuntimeError(f"pg_dumpall failed (rc={pg_proc.returncode}): {pg_err.decode(errors='replace').strip()}")
    if zstd_proc.returncode != 0:
        raise RuntimeError(f"zstd failed (rc={zstd_proc.returncode}): {zstd_err.decode(errors='replace').strip()}")
    os.chmod(out_file, 0o600)
    size = out_file.stat().st_size
    if size <= 1024:
        raise RuntimeError(f"PostgreSQL dump unexpectedly small: {size} bytes")
    log(f"PostgreSQL dump OK ({size} B): {out_file}")
    return {"file": str(out_file), "bytes": size}


def snapshot_redis(redis_dir: Path) -> dict[str, Any]:
    log("Triggering sub2api-redis SAVE")
    proc = run_cmd(["docker", "exec", "sub2api-redis", "redis-cli", "save"], check=False)
    save_method = "save"
    if proc.returncode != 0:
        log(f"redis-cli save failed (rc={proc.returncode}), trying bgsave")
        proc = run_cmd(["docker", "exec", "sub2api-redis", "redis-cli", "bgsave"], check=False)
        save_method = "bgsave"
        if proc.returncode != 0:
            raise RuntimeError(f"redis-cli save/bgsave failed: {proc.stderr.strip()}")
    copied: list[dict[str, Any]] = []
    if REDIS_DATA_DIR.is_dir():
        dump_rdb = REDIS_DATA_DIR / "dump.rdb"
        if dump_rdb.is_file():
            dst = redis_dir / "dump.rdb"
            shutil.copy2(dump_rdb, dst)
            os.chmod(dst, 0o600)
            copied.append({"file": str(dst), "bytes": dst.stat().st_size})
        aof_dir = REDIS_DATA_DIR / "appendonlydir"
        if aof_dir.is_dir():
            dst_aof = redis_dir / "appendonlydir"
            shutil.copytree(aof_dir, dst_aof, copy_function=shutil.copy2)
            for root_p, dirnames, filenames in os.walk(dst_aof):
                os.chmod(root_p, 0o700)
                for fn in filenames:
                    fp = Path(root_p) / fn
                    os.chmod(fp, 0o600)
                    copied.append({"file": str(fp), "bytes": fp.stat().st_size})
    log(f"Redis snapshot OK ({save_method}, {len(copied)} files)")
    return {"method": save_method, "files": copied}


def write_private_text(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    os.chmod(path, 0o600)


def collect_docker_topology() -> list[dict[str, Any]]:
    ps_proc = run_cmd(["docker", "ps", "-aq"], check=False)
    if ps_proc.returncode != 0:
        return []
    ids = [line.strip() for line in ps_proc.stdout.splitlines() if line.strip()]
    if not ids:
        return []
    insp = run_cmd(["docker", "inspect", *ids], check=True)
    raw_items = json.loads(insp.stdout)
    sanitized: list[dict[str, Any]] = []
    for c in raw_items:
        cfg = c.get("Config") or {}
        hc = c.get("HostConfig") or {}
        ns = c.get("NetworkSettings") or {}
        st = c.get("State") or {}
        nets = {}
        for net_name, net_val in (ns.get("Networks") or {}).items():
            nets[net_name] = {
                "IPAddress": net_val.get("IPAddress"),
                "Aliases": net_val.get("Aliases"),
                "MacAddress": net_val.get("MacAddress"),
            }
        # Deliberately exclude Config.Env so secrets are never duplicated in metadata.
        sanitized.append(
            {
                "Name": (c.get("Name") or "").lstrip("/"),
                "Image": cfg.get("Image") or c.get("Image"),
                "ImageID": c.get("Image"),
                "Entrypoint": cfg.get("Entrypoint"),
                "Cmd": cfg.get("Cmd"),
                "WorkingDir": cfg.get("WorkingDir"),
                "User": cfg.get("User"),
                "Labels": {
                    k: v
                    for k, v in (cfg.get("Labels") or {}).items()
                    if not any(s in k.lower() for s in ("secret", "token", "password", "key"))
                },
                "RestartPolicy": hc.get("RestartPolicy"),
                "NetworkMode": hc.get("NetworkMode"),
                "PortBindings": hc.get("PortBindings"),
                "Binds": hc.get("Binds"),
                "CapAdd": hc.get("CapAdd"),
                "SecurityOpt": hc.get("SecurityOpt"),
                "Mounts": c.get("Mounts"),
                "Ports": ns.get("Ports"),
                "Networks": nets,
                "Status": st.get("Status"),
            }
        )
    sanitized.sort(key=lambda x: x["Name"])
    return sanitized


def collect_system_metadata(sys_dir: Path) -> list[str]:
    files_written: list[str] = []

    def save_cmd(filename: str, cmd: list[str]) -> None:
        proc = run_cmd(cmd, check=False)
        out = proc.stdout if proc.returncode == 0 else f"# command failed rc={proc.returncode}\n{proc.stderr}"
        target = sys_dir / filename
        write_private_text(target, out)
        files_written.append(str(target))

    save_cmd("dpkg-selections.txt", ["dpkg", "--get-selections"])
    save_cmd("systemd-unit-files.txt", ["systemctl", "list-unit-files", "--no-pager"])
    save_cmd("iptables.rules", ["iptables-save"])
    save_cmd("ip6tables.rules", ["ip6tables-save"])

    if VENV_PIP.is_file():
        save_cmd("oci-amd-watcher-requirements.txt", [str(VENV_PIP), "freeze"])
    else:
        target = sys_dir / "oci-amd-watcher-requirements.txt"
        write_private_text(target, "# /opt/oci-amd-watcher/venv/bin/pip not found\n")
        files_written.append(str(target))

    parts = ["=== findmnt ==="]
    parts.append(run_cmd(["findmnt"], check=False).stdout.strip())
    parts.append("\n=== lsblk -f ===")
    parts.append(run_cmd(["lsblk", "-f"], check=False).stdout.strip())
    parts.append("\n=== loop disk uuids ===")
    for pattern_dir in (Path("/opt/muse-box/disk"), Path("/opt/dot-box/disk")):
        if pattern_dir.is_dir():
            for uuid_file in sorted(pattern_dir.glob("*.uuid")):
                parts.append(f"{uuid_file}: {uuid_file.read_text(encoding='utf-8', errors='replace').strip()}")
    mounts_file = sys_dir / "mounts-and-loopbacks.txt"
    write_private_text(mounts_file, "\n".join(parts) + "\n")
    files_written.append(str(mounts_file))

    topo_file = sys_dir / "docker-topology.json"
    write_private_text(topo_file, json.dumps(collect_docker_topology(), indent=2, ensure_ascii=False) + "\n")
    files_written.append(str(topo_file))

    log(f"System metadata OK ({len(files_written)} files)")
    return files_written


def main() -> int:
    os.umask(0o077)
    if os.geteuid() != 0:
        print("ERROR: oracle-stage-snapshots.py must run as root", file=sys.stderr)
        return 1

    dirs = recreate_staging_dirs()
    tm_res = run_token_monitor_backup()
    sqlite_res, sqlite_skipped = snapshot_all_sqlite(dirs["sqlite"])
    pg_res = dump_postgres(dirs["postgres"])
    redis_res = snapshot_redis(dirs["redis"])
    sys_files = collect_system_metadata(dirs["system"])

    manifest = {
        "timestamp": utc_now(),
        "token_monitor_daily_backup": tm_res,
        "sqlite_count": len(sqlite_res),
        "sqlite_all_ok": all(x["integrity"] == "ok" for x in sqlite_res),
        "sqlite_snapshots": sqlite_res,
        "sqlite_skipped": sqlite_skipped,
        "postgres": pg_res,
        "redis": redis_res,
        "system_files": sys_files,
    }
    manifest_path = STAGING_ROOT / "staging-manifest.json"
    write_private_text(manifest_path, json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    log(
        f"Staging complete: sqlite={len(sqlite_res)} (all ok), "
        f"skipped={len(sqlite_skipped)}, pg={pg_res['bytes']} B, "
        f"redis_files={len(redis_res['files'])}, sys_files={len(sys_files)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
