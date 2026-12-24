#!/usr/bin/env python3
"""Apple's full macOS installers (InstallAssistant.pkg) from Apple's software update catalog.

  macos_installer.py list                      the full installers Apple lists (newest first)
  macos_installer.py info [--major 26]          the installer download would pick, as JSON
  macos_installer.py download --out <dir> [--major 26] [--version 26.x] [--max-bytes N (test: a prefix only)]
                                               downloads the newest (or that) InstallAssistant.pkg, resumable, and
                                               checks it against Apple's chunklist (IntegrityDataURL)

Nothing is redistributed: every byte comes from Apple's servers on the user's machine.
"""
import argparse
import hashlib
import json
import os
import plistlib
import re
import struct
import sys
import time
import urllib.request

CATALOGS = [
    "https://swscan.apple.com/content/catalogs/others/index-26-15-14-13-12-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9"
    "-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog",
    "https://swscan.apple.com/content/catalogs/others/index-15-14-13-12-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9"
    "-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog",
]
UA = {"User-Agent": "Software%20Update/1 CFNetwork/1 Darwin/25"}


def fetch(url, tries=3):
    for i in range(tries):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=60) as r:
                return r.read()
        except OSError as e:
            if i == tries - 1:
                raise
            print(f"  retry ({e})", file=sys.stderr)
            time.sleep(3 * (i + 1))


def installers():
    for url in CATALOGS:
        try:
            cat = plistlib.loads(fetch(url))
            break
        except Exception as e:                                       # noqa: BLE001
            print(f"  catalog {url[:80]}...: {e}", file=sys.stderr)
    else:
        sys.exit("no Apple catalog reachable")
    out = []
    for pid, p in cat.get("Products", {}).items():
        if "InstallAssistantPackageIdentifiers" not in p.get("ExtendedMetaInfo", {}):
            continue
        pkg = next((x for x in p.get("Packages", []) if x.get("URL", "").endswith("InstallAssistant.pkg")), None)
        dist = p.get("Distributions", {}).get("English") or p.get("Distributions", {}).get("en")
        if not pkg or not dist:
            continue
        try:
            d = fetch(dist).decode("utf-8", "replace")
        except OSError:
            continue
        v = re.search(r"<key>VERSION</key>\s*<string>([^<]+)</string>", d)
        b = re.search(r"<key>BUILD</key>\s*<string>([^<]+)</string>", d)
        if not v:
            continue
        out.append({"product": pid, "version": v.group(1), "build": b.group(1) if b else "?",
                    "url": pkg["URL"], "size": pkg.get("Size", 0), "integrity": pkg.get("IntegrityDataURL", ""),
                    "beta": "beta" in d.lower() or "seed" in pkg["URL"].lower()})
    key = lambda i: [int(x) for x in re.findall(r"\d+", i["version"])]      # noqa: E731
    return sorted(out, key=key, reverse=True)


def verify_chunklist(path, cnk, partial=False):
    """Apple chunklist: 'CNKL' header, then (uint32 size, 32-byte SHA-256) per chunk. partial: the chunks the file holds."""
    magic, hsize, _ver, method, _sig, _pad, count, off, _sigoff = struct.unpack("<4sIBBBBQQQ", cnk[:36])
    if magic != b"CNKL" or method != 1:
        raise ValueError("not a SHA-256 chunklist")
    have, ok = os.path.getsize(path), 0
    with open(path, "rb") as f:
        for i in range(count):
            size, digest = struct.unpack("<I32s", cnk[off + 36 * i: off + 36 * (i + 1)])
            if partial and f.tell() + size > have:
                break
            if hashlib.sha256(f.read(size)).digest() != digest:
                raise ValueError(f"chunk {i + 1}/{count} does not match Apple's chunklist")
            ok += 1
        if not partial and f.read(1):
            raise ValueError("file is longer than Apple's chunklist")
    if not ok:
        raise ValueError("no whole chunk to check")
    return ok, count


def download(item, outdir, max_bytes=0):
    os.makedirs(outdir, exist_ok=True)
    dst = os.path.join(outdir, "InstallAssistant.pkg")
    part = dst + ".part"
    total = min(item["size"], max_bytes) if max_bytes else item["size"]
    if max_bytes:
        dst += ".test"
        part = dst + ".part"
    src = part + ".src"                       # which package a partial download belongs to
    if os.path.exists(part) and os.path.exists(src) and open(src).read().strip() != item["url"]:
        print("  the partial download is of another macOS version; starting again")
        os.remove(part)
    with open(src, "w") as f:
        f.write(item["url"] + "\n")
    if os.path.exists(dst) and os.path.getsize(dst) == total:
        print(f"  have {dst}")
    else:
        if os.path.exists(part):
            print(f"  carrying on from {os.path.getsize(part) / 1e6:.1f} MB already downloaded")
        for attempt in range(8):
            have = os.path.getsize(part) if os.path.exists(part) else 0
            rng = f"bytes={have}-{total - 1}" if max_bytes else f"bytes={have}-"
            req = urllib.request.Request(item["url"], headers=dict(UA, Range=rng) if have or max_bytes else UA)
            try:
                with urllib.request.urlopen(req, timeout=60) as r, open(part, "ab" if have and r.status == 206 else "wb") as f:
                    done = have if have and r.status == 206 else 0
                    t0, last = time.time(), 0
                    while done < total:
                        buf = r.read(min(1 << 20, total - done))
                        if not buf:
                            break
                        f.write(buf)
                        done += len(buf)
                        if time.time() - last > 1:
                            last = time.time()
                            print(f"{done / 1e6:.1f}/{total / 1e6:.1f} MB | {100 * done / max(total, 1):.1f}% downloaded",
                                  end="\r", flush=True)
                print()
                if os.path.getsize(part) >= total:
                    break
            except OSError as e:
                print(f"\n  interrupted ({e}); resuming ({attempt + 1}/8)")
                time.sleep(5 * (attempt + 1))
        if os.path.getsize(part) != total:
            sys.exit(f"download incomplete: {os.path.getsize(part)} of {total} bytes")
        os.replace(part, dst)
    if os.path.exists(src):
        os.remove(src)
    if item["integrity"]:
        cnk = fetch(item["integrity"])
        if cnk[:4] == b"CNKL":
            print("  checking against Apple's chunklist ...")
            try:
                ok, count = verify_chunklist(dst, cnk, partial=bool(max_bytes))
            except ValueError as e:
                os.remove(dst)                    # a broken copy must not be kept or resumed
                sys.exit(f"The download does not match Apple's checksums ({e}); it was deleted. Press the button again to download it fresh.")
            print(f"  [OK] {ok} of {count} chunks match Apple's chunklist" + (" (test: a prefix only)" if max_bytes else ""))
        else:
            print(f"  Apple's integrity file is not a chunklist ({cnk[:4]!r}); macOS's installer checks the package's own signature")
    with open(dst, "rb") as f:
        if f.read(4) != b"xar!":
            sys.exit(f"{dst} is not an installer package (xar)")
    with open(os.path.join(outdir, "InstallAssistant.txt"), "w") as f:
        f.write(f"macOS {item['version']} ({item['build']}) {item['url']}\n")
    return dst


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    i = sub.add_parser("info")
    i.add_argument("--major", default="26")
    d = sub.add_parser("download")
    d.add_argument("--out", required=True)
    d.add_argument("--major", default="26")
    d.add_argument("--version")
    d.add_argument("--max-bytes", type=int, default=0)
    a = ap.parse_args()
    items = installers()
    if a.cmd == "list":
        for i in items:
            print(f"{i['version']:<10} {i['build']:<10} {i['size'] / 1e9:5.1f} GB  {'beta ' if i['beta'] else ''}{i['url']}")
        return
    want = getattr(a, "version", None)
    cand = [i for i in items if not i["beta"] and (i["version"] == want if want else i["version"].split(".")[0] == a.major)]
    if not cand:
        sys.exit(f"no full installer for macOS {want or a.major} in Apple's catalog")
    if a.cmd == "info":
        print(json.dumps({k: cand[0][k] for k in ("version", "build", "size", "url")}))
        return
    print(f"  macOS {cand[0]['version']} ({cand[0]['build']}), {cand[0]['size'] / 1e9:.1f} GB from Apple")
    download(cand[0], a.out, a.max_bytes)


if __name__ == "__main__":
    main()
