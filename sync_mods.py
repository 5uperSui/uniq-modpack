#!/usr/bin/env python3
"""Zero-dependency client mod sync for mcmods (Prism Launcher Pre-launch command
or standalone terminal use — Linux, macOS, and Windows with Python 3).

Safety guarantees for players' own mods:
  - Verifies every downloaded jar against its SHA-1 hash before replacing.
  - Skips server-only mods (fabric.mod.json environment == "server").
  - Replaces older versions cleanly by Fabric mod_id or explicit server `replaces`.
  - ONLY removes jars it previously synced (or older versions of a synced mod).
    Personal client mods/shaders added by players are NEVER touched or deleted.
  - If exclude_client_mods is enabled on the server, previously synced
    client-only mods are also preserved rather than deleted.
  - Exits 0 if offline/unreachable so Minecraft still launches.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
import zipfile

STATE_FILENAME = ".mcmods-sync-state.json"


def _log(msg: str) -> None:
    print(f"[mcmods-sync] {msg}", flush=True)


def _load_state(path: str) -> dict:
    if os.path.exists(path):
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
                if isinstance(data, dict):
                    data.setdefault("synced_files", [])
                    data.setdefault("jar_cache", {})
                    return data
        except (OSError, json.JSONDecodeError):
            pass
    return {"synced_files": [], "jar_cache": {}}


def _save_state(path: str, state: dict) -> None:
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, indent=2)
    os.replace(tmp, path)


def _inspect_local_jar(full_path: str, cache: dict) -> dict:
    fname = os.path.basename(full_path)
    st = os.stat(full_path)
    sig = f"{st.st_mtime_ns}:{st.st_size}"
    cached = cache.get(fname)
    if cached and cached.get("sig") == sig and "env" in cached:
        return cached

    sha1 = hashlib.sha1()
    with open(full_path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 256), b""):
            sha1.update(chunk)

    mod_id = None
    env = "*"
    try:
        with zipfile.ZipFile(full_path, "r") as zf:
            if "fabric.mod.json" in zf.namelist():
                meta = json.loads(zf.read("fabric.mod.json").decode("utf-8", errors="replace"))
                mod_id = meta.get("id")
                raw_env = meta.get("environment")
                if isinstance(raw_env, str) and raw_env.strip():
                    env = raw_env.strip().lower()
    except (OSError, zipfile.BadZipFile, json.JSONDecodeError, KeyError):
        pass

    entry = {"sig": sig, "sha1": sha1.hexdigest(), "mod_id": mod_id, "env": env}
    cache[fname] = entry
    return entry


def _fetch_json(url: str, timeout: float = 6.0) -> dict:
    req = urllib.request.Request(url, headers={"User-Agent": "mcmods-sync/1.2"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _download_jar(download_url: str, filename: str, dest_dir: str, expected_sha1: str) -> None:
    dest = os.path.join(dest_dir, filename)
    tmp = dest + ".part"
    req = urllib.request.Request(download_url, headers={"User-Agent": "mcmods-sync/1.2"})
    sha1 = hashlib.sha1()
    try:
        with urllib.request.urlopen(req, timeout=90) as resp, open(tmp, "wb") as out:
            while True:
                chunk = resp.read(1024 * 256)
                if not chunk:
                    break
                sha1.update(chunk)
                out.write(chunk)
        if expected_sha1 and sha1.hexdigest().lower() != expected_sha1.lower():
            raise RuntimeError(f"SHA-1 mismatch for {filename}")
        os.replace(tmp, dest)
    except Exception:
        if os.path.exists(tmp):
            try:
                os.remove(tmp)
            except OSError:
                pass
        raise


def _check_prism_loader(mods_dir: str, server_mc: str, server_loader: str) -> None:
    inst_dir = os.path.dirname(os.path.dirname(os.path.abspath(mods_dir)))
    pack_json = os.path.join(inst_dir, "mmc-pack.json")
    if not os.path.isfile(pack_json):
        return
    try:
        with open(pack_json, "r", encoding="utf-8") as f:
            data = json.load(f)
        for comp in data.get("components", []):
            uid = comp.get("uid")
            ver = comp.get("version", "")
            if uid == "net.minecraft" and server_mc and ver and ver != server_mc:
                _log(f"NOTE: Server is on Minecraft {server_mc}, but this Prism instance is on {ver}.")
            elif uid == "net.fabricmc.fabric-loader" and server_loader and ver and ver != server_loader:
                _log(f"NOTE: Server uses Fabric Loader {server_loader}, while this instance uses {ver}.")
    except (OSError, json.JSONDecodeError):
        pass


def sync(
    mods_dir: str,
    base_url: str = "",
    manifest_url: str = "",
    include_server_only: bool = False,
    dry_run: bool = False,
) -> int:
    os.makedirs(mods_dir, exist_ok=True)
    state_path = os.path.join(mods_dir, STATE_FILENAME)
    state = _load_state(state_path)
    prev_synced = set(state.get("synced_files") or [])
    cache = state.get("jar_cache") or {}

    target_url = manifest_url.strip() if manifest_url else f"{base_url.rstrip('/')}/api/sync/manifest"
    try:
        manifest = _fetch_json(target_url, timeout=6.0)
    except (urllib.error.URLError, TimeoutError, OSError, json.JSONDecodeError) as e:
        _log(f"Could not reach {target_url} ({e}) -- skipping sync so Minecraft can still launch.")
        return 0

    exclude_client = bool(manifest.get("exclude_client_mods", False))
    server_mods = manifest.get("mods") or []
    wanted = [
        m for m in server_mods
        if include_server_only or m.get("environment") != "server"
    ]
    wanted_by_name = {m["filename"]: m for m in wanted}
    wanted_by_id = {m["mod_id"]: m for m in wanted if m.get("mod_id")}
    replaces_files: set[str] = set()
    replaces_ids: set[str] = set()
    for m in wanted:
        for rf in (m.get("replaces_files") or []):
            replaces_files.add(rf)
        for ri in (m.get("replaces_ids") or []):
            replaces_ids.add(ri)

    local_files = sorted(
        f for f in os.listdir(mods_dir)
        if f.lower().endswith(".jar") and os.path.isfile(os.path.join(mods_dir, f))
    )
    local_info: dict[str, dict] = {}
    for fname in local_files:
        local_info[fname] = _inspect_local_jar(os.path.join(mods_dir, fname), cache)

    for k in list(cache.keys()):
        if k not in local_info:
            del cache[k]

    to_download = []
    for fname, smod in wanted_by_name.items():
        loc = local_info.get(fname)
        if loc and loc["sha1"].lower() == (smod.get("sha1") or "").lower():
            continue
        to_download.append(smod)

    to_remove = []
    personal_kept = 0
    for fname, loc in local_info.items():
        if fname in wanted_by_name:
            continue
        mod_id = loc.get("mod_id")
        is_replaced = (
            (mod_id and (mod_id in wanted_by_id or mod_id in replaces_ids))
            or (fname in replaces_files)
        )
        is_dropped_server_mod = fname in prev_synced and not (exclude_client and loc.get("env") == "client")
        if is_replaced or is_dropped_server_mod:
            to_remove.append(fname)
        else:
            personal_kept += 1

    if not to_download and not to_remove:
        note = f" Kept {personal_kept} personal mod(s) untouched." if personal_kept else ""
        _log(f"Already up to date ({len(wanted)} server mods matched).{note}")
        _check_prism_loader(mods_dir, manifest.get("minecraft_version", ""), manifest.get("loader_version", ""))
        if not dry_run:
            state["synced_files"] = sorted(wanted_by_name.keys())
            state["jar_cache"] = cache
            _save_state(state_path, state)
        return 0

    _log(f"Syncing {len(to_download)} new/updated mod(s), cleaning up {len(to_remove)} old jar(s)...")
    if dry_run:
        for m in to_download:
            _log(f"  [dry-run] + {m['filename']}")
        for f in to_remove:
            _log(f"  [dry-run] - {f}")
        if personal_kept:
            _log(f"  [dry-run] Kept {personal_kept} personal mod(s) untouched.")
        return 0

    errors = []
    if to_download:
        def _dl(m: dict):
            dl_url = m.get("url")
            if not dl_url:
                if not base_url:
                    raise RuntimeError(f"No download URL in manifest for {m['filename']}")
                dl_url = f"{base_url.rstrip('/')}/api/sync/file/{urllib.parse.quote(m['filename'])}"
            _download_jar(dl_url, m["filename"], mods_dir, m.get("sha1", ""))
            _log(f"  + {m['filename']}")

        with ThreadPoolExecutor(max_workers=min(6, len(to_download))) as pool:
            futs = [(m["filename"], pool.submit(_dl, m)) for m in to_download]
            for fname, fut in futs:
                try:
                    fut.result()
                except Exception as e:
                    errors.append(f"{fname}: {e}")
                    _log(f"  ! Failed {fname}: {e}")

    if not errors:
        for fname in to_remove:
            p = os.path.join(mods_dir, fname)
            if os.path.exists(p):
                os.remove(p)
                _log(f"  - {fname}")
        for m in to_download:
            p = os.path.join(mods_dir, m["filename"])
            if os.path.isfile(p):
                _inspect_local_jar(p, cache)
        state["synced_files"] = sorted(wanted_by_name.keys())
        state["jar_cache"] = cache
        _save_state(state_path, state)
        note = f" Kept {personal_kept} personal mod(s) untouched." if personal_kept else ""
        _log(f"Sync complete!{note}")
    else:
        _log(f"Sync finished with {len(errors)} error(s); kept old jars untouched.")

    _check_prism_loader(mods_dir, manifest.get("minecraft_version", ""), manifest.get("loader_version", ""))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync local Minecraft mods with mcmods.")
    parser.add_argument("--url", default="", help="LAN mcmods dashboard URL (e.g. http://192.168.1.14:5000)")
    parser.add_argument("--manifest", default="", help="Public manifest.json URL (e.g. GitHub raw URL)")
    parser.add_argument(
        "--mods-dir",
        default="",
        help="Path to local client mods directory (defaults to $INST_MC_DIR/mods when run from Prism Launcher)",
    )
    parser.add_argument("--include-server-only", action="store_true", help="Also sync server-only mods")
    parser.add_argument("--dry-run", action="store_true", help="Show what would change without modifying files")
    args = parser.parse_args()

    if not args.url and not args.manifest:
        args.url = "http://192.168.1.14:5000"

    mods_dir = args.mods_dir
    if not mods_dir:
        inst_mc = os.environ.get("INST_MC_DIR", "")
        if inst_mc:
            mods_dir = os.path.join(inst_mc, "mods")
        else:
            parser.error("--mods-dir is required outside Prism Launcher (INST_MC_DIR not set)")

    return sync(
        mods_dir=mods_dir,
        base_url=args.url,
        manifest_url=args.manifest,
        include_server_only=args.include_server_only,
        dry_run=args.dry_run,
    )


if __name__ == "__main__":
    sys.exit(main())
