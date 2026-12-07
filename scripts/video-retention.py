#!/usr/bin/env python3
"""Read-only inventory of local video production bundles."""

import argparse
from datetime import datetime, time, timedelta
import json
import os
from pathlib import Path
import stat
import subprocess
from unicodedata import normalize
from urllib.parse import urlparse
from zoneinfo import ZoneInfo


GENERATED = ("output", "output-regen")
BERLIN = ZoneInfo("Europe/Berlin")
PRIVATE_NAMES = {".env", ".git", "credentials", "secrets", "token", "tokens"}
PRIVATE_SUFFIXES = {".key", ".pem", ".p12", ".pfx", ".kdbx"}


def parse_date(value):
    date = datetime.fromisoformat(value)
    if date.tzinfo is None:
        if len(value) != 10:
            raise ValueError(f"Add an offset to the timestamp {value!r}. A date alone uses Berlin time.")
        date = date.replace(tzinfo=BERLIN)
    return date


def read_publications(path):
    if path is None:
        return {}
    with path.open(encoding="utf-8") as file:
        entries = json.load(file)
    if not isinstance(entries, dict):
        raise ValueError("The publication list must be a JSON object keyed by video slug.")
    result = {}
    for slug, record in entries.items():
        url = urlparse(record["url"])
        video_link = (
            (url.hostname == "youtu.be" and len(url.path.split("/")) == 2 and len(url.path) > 1)
            or (url.hostname in {"www.youtube.com", "youtube.com"}
                and ((url.path == "/watch" and any(part.startswith("v=") and len(part) > 2 for part in url.query.split("&")))
                     or url.path.startswith(("/shorts/", "/live/")) and len(url.path.split("/")) == 3 and not url.path.endswith("/")))
            or (url.hostname in {"tiktok.com", "www.tiktok.com"} and "/video/" in url.path and url.path.rsplit("/", 1)[-1].isdigit())
            or (url.hostname in {"instagram.com", "www.instagram.com"}
                and len(url.path.strip("/").split("/")) == 2 and url.path.startswith(("/reel/", "/p/")))
        )
        if url.scheme != "https" or url.username or url.password or not video_link:
            raise ValueError(f"{slug}: provide the verified live post permalink.")
        roots = record["roots"]
        allowed_roots = {f"{parent}/{slug}" for parent in GENERATED}
        if not isinstance(roots, list) or not roots or not all(root in allowed_roots for root in roots):
            raise ValueError(f"{slug}: list the reviewed output roots for this slug.")
        result[slug] = {"published_at": parse_date(record["published_at"]), "url": record["url"],
                        "roots": set(roots)}
    return result


def tracked_paths(root):
    environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    command = ["/usr/bin/git", "-C", str(root)]
    top_level = subprocess.check_output(command + ["rev-parse", "--show-toplevel"], env=environment)
    if Path(os.fsdecode(top_level.rstrip(b"\n"))).resolve() != root:
        raise ValueError("The chosen folder must be the root of the production Git checkout.")
    process = subprocess.run(
        command + ["ls-files", "-z", "--", *GENERATED],
        check=True, stdout=subprocess.PIPE, env=environment,
    )
    return {path_key(os.fsdecode(name)) for name in process.stdout.split(b"\0") if name}


def path_key(path):
    return normalize("NFD", path).casefold()


def inventory(root, cutoff, publications):
    tracked = tracked_paths(root)
    root_device = root.stat().st_dev
    bundles = {}
    skipped_roots = []
    standalone_entries = 0
    for name in GENERATED:
        output = root / name
        if not output.exists() and not output.is_symlink():
            continue
        info = output.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_dev != root_device:
            skipped_roots.append(name)
            continue
        for child in output.iterdir():
            if child.name.startswith("."):
                continue
            info = child.lstat()
            if not stat.S_ISDIR(info.st_mode) or info.st_dev != root_device:
                standalone_entries += 1
                continue
            bundle = bundles.setdefault(child.name, {
                "slug": child.name, "roots": [], "latest_mtime": 0.0, "bytes": 0, "tracked_bytes": 0,
                "files": 0, "tracked_files": 0, "unsafe_entries": 0,
            })
            bundle["roots"].append(str(child.relative_to(root)))
            inspect_tree(root, child, bundle, root_device, tracked)

    for bundle in bundles.values():
        latest = datetime.fromtimestamp(bundle["latest_mtime"], BERLIN)
        bundle["last_modified"] = latest.isoformat() if bundle["latest_mtime"] else None
        del bundle["latest_mtime"]
        bundle["roots"].sort()
        record = publications.get(bundle["slug"])
        if record and record["roots"] != set(bundle["roots"]):
            record = None
        bundle["publication"] = (
            {"published_at": record["published_at"].isoformat(), "url": record["url"]} if record else None
        )
        if bundle["unsafe_entries"]:
            bundle["status"] = "review-unsafe-entries"
        elif not bundle["files"]:
            bundle["status"] = "no-untracked-files"
        elif latest >= cutoff or (record and record["published_at"] >= cutoff):
            bundle["status"] = "keep-recent"
        elif record is None:
            bundle["status"] = "needs-publication-proof"
        else:
            bundle["status"] = "eligible-for-backup"
    return sorted(bundles.values(), key=lambda row: (-row["bytes"], row["slug"])), skipped_roots, standalone_entries


def inspect_tree(root, directory, bundle, root_device, tracked):
    pending = [directory]
    while pending:
        parent = pending.pop()
        try:
            parent_info = parent.lstat()
            if not stat.S_ISDIR(parent_info.st_mode) or parent_info.st_dev != root_device:
                bundle["unsafe_entries"] += 1
                continue
            bundle["latest_mtime"] = max(bundle["latest_mtime"], parent_info.st_mtime)
            for path in parent.iterdir():
                if path.name == ".DS_Store":
                    continue
                try:
                    info = path.lstat()
                except OSError:
                    bundle["unsafe_entries"] += 1
                    continue
                suspicious = (path.name.lower() in PRIVATE_NAMES or path.name.lower().startswith(".env.")
                              or path.suffix.lower() in PRIVATE_SUFFIXES)
                if info.st_dev != root_device or suspicious:
                    bundle["unsafe_entries"] += 1
                elif stat.S_ISDIR(info.st_mode):
                    pending.append(path)
                elif stat.S_ISREG(info.st_mode):
                    bundle["latest_mtime"] = max(bundle["latest_mtime"], info.st_mtime)
                    size = info.st_blocks * 512
                    if path_key(str(path.relative_to(root))) in tracked:
                        bundle["tracked_files"] += 1
                        bundle["tracked_bytes"] += size
                    elif info.st_nlink > 1:
                        bundle["unsafe_entries"] += 1
                    else:
                        bundle["files"] += 1
                        bundle["bytes"] += size
                else:
                    bundle["unsafe_entries"] += 1
        except OSError:
            bundle["unsafe_entries"] += 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="Video project directory")
    parser.add_argument("--published", type=Path, help="Reviewed JSON list of verified live links and publication dates")
    parser.add_argument("--as-of", help="ISO date or offset timestamp; a date alone means start of that day in Berlin")
    parser.add_argument("--days", type=int, default=30)
    parser.add_argument("--json", action="store_true", help="Return machine-readable inventory on stdout")
    args = parser.parse_args()
    if args.days < 1:
        parser.error("--days must be at least one")
    try:
        root = args.root.expanduser().resolve(strict=True)
        now = parse_date(args.as_of).astimezone(BERLIN) if args.as_of else datetime.now(BERLIN)
        cutoff = datetime.combine(now.date() - timedelta(days=args.days), time.min, tzinfo=BERLIN)
        bundles, skipped_roots, standalone = inventory(root, cutoff, read_publications(args.published))
    except (OSError, KeyError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Inventory failed: {error}\n")

    totals = {}
    for row in bundles:
        total = totals.setdefault(row["status"], {"bundles": 0, "bytes": 0})
        total["bundles"] += 1
        total["bytes"] += row["bytes"]
    if args.json:
        print(json.dumps({"root": str(root), "cutoff": cutoff.isoformat(), "totals": totals, "bundles": bundles,
                          "skipped_roots": skipped_roots, "standalone_entries": standalone}, indent=2))
    else:
        print(f"Cutoff: {cutoff.date()} at midnight Berlin time ({args.days} days before the report date)")
        for status, total in sorted(totals.items()):
            print(f"{status:28s} {total['bundles']:3d} bundles   {total['bytes'] / (1024 ** 3):6.2f} GiB")
        if skipped_roots or standalone:
            print(f"Skipped roots: {', '.join(skipped_roots) or 'none'}. Standalone entries: {standalone}.")
        print("Largest video bundles awaiting publication proof:")
        for row in [row for row in bundles if row["status"] == "needs-publication-proof"][:8]:
            print(f"  {row['bytes'] / (1024 ** 2):8.0f} MiB   {row['slug']}")


if __name__ == "__main__":
    main()
