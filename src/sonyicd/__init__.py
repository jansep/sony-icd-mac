"""sonyicd: list and copy recordings from a Sony ICD-PX720 on macOS."""

from __future__ import annotations

import argparse
import os
import plistlib
import shutil
import subprocess
import sys
import time
from pathlib import Path

from .device import ICD, ICDBusy, ICDError, Message, find_device

DEFAULT_DEST = Path.home() / "Music" / "IC Recorder"
AGENT_LABEL = "local.sonyicd.autosync"
AGENT_PLIST = Path.home() / "Library" / "LaunchAgents" / f"{AGENT_LABEL}.plist"

_BITRATES = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]


def _mp3_kbps(head: bytes) -> int | None:
    if len(head) < 4 or head[0] != 0xFF or head[1] & 0xE0 != 0xE0:
        return None
    idx = head[2] >> 4
    return _BITRATES[idx] if 0 < idx < len(_BITRATES) else None


def _hms(seconds: float) -> str:
    s = int(seconds)
    return f"{s // 3600}:{s // 60 % 60:02d}:{s % 60:02d}"


def _mb(n: int) -> str:
    return f"{n / 1e6:,.1f} MB" if n >= 1e6 else f"{n / 1e3:,.0f} KB"


def _all_messages(icd: ICD):
    for f in icd.folders():
        yield f, icd.messages(f)


def cmd_info(args):
    with ICD() as icd:
        ident = icd.identify()
        print(f"Model: {ident['model']}   device id: {ident['id']}")
        for f in icd.folders():
            print(f"  Folder {f.name}: {f.count} recording(s)")


def cmd_ls(args):
    with ICD() as icd:
        any_ = False
        for f, msgs in _all_messages(icd):
            for m in msgs:
                any_ = True
                kbps = _mp3_kbps(icd.read_units(m.folder, m.number, 1, 1)[m.extents[0][0] % 0x400:])
                dur = _hms(m.size * 8 / (kbps * 1000)) if kbps else "?"
                when = m.recorded.strftime("%Y-%m-%d %H:%M:%S") if m.recorded else "unknown date"
                print(f"{f.name}/{m.number:<3} {m.filename:<24} {when}  {dur:>9}  "
                      f"{_mb(m.size):>10}  {kbps or '?'} kbps")
        if not any_:
            print("No recordings on the device.")


def _progress(label):
    t0 = time.monotonic()

    def cb(done, total):
        rate = done / max(time.monotonic() - t0, 1e-6)
        sys.stderr.write(f"\r  {label}: {done * 100 // max(total, 1):3d}%  "
                         f"{_mb(done)} / {_mb(total)}  {rate / 1e6:.1f} MB/s ")
        sys.stderr.flush()
    return cb


def _save(icd: ICD, m: Message, folder_name: str, dest: Path, quiet=False) -> Path | None:
    target_dir = dest / folder_name
    target_dir.mkdir(parents=True, exist_ok=True)
    target = target_dir / m.filename
    if target.exists() and target.stat().st_size == m.size:
        return None
    tmp = target.with_suffix(".part")
    with open(tmp, "wb") as fh:
        icd.download(m, fh, progress=None if quiet else _progress(f"{folder_name}/{m.filename}"))
    if not quiet:
        sys.stderr.write("\n")
    if tmp.stat().st_size != m.size:
        raise ICDError(f"{m.filename}: got {tmp.stat().st_size} bytes, expected {m.size}")
    if m.recorded:
        ts = m.recorded.timestamp()
        os.utime(tmp, (ts, ts))
    tmp.replace(target)
    return target


def _select(icd: ICD, specs: list[str]):
    """Yield (folder, message) for specs like 'A/2', 'A', or a title."""
    for f, msgs in _all_messages(icd):
        for m in msgs:
            if not specs:
                yield f, m
                continue
            for s in specs:
                fol, _, num = s.partition("/")
                if (fol.upper() == f.name.upper() and (not num or num == str(m.number))) \
                        or s in (m.title, m.filename):
                    yield f, m
                    break


def cmd_get(args):
    dest = Path(args.dest).expanduser()
    with ICD() as icd:
        found = False
        for f, m in _select(icd, args.which):
            found = True
            p = _save(icd, m, f.name, dest)
            print(f"saved {p}" if p else f"already have {dest / f.name / m.filename}")
        if not found:
            sys.exit("nothing matched " + " ".join(args.which))


def _notify(text):
    subprocess.run(["osascript", "-e", f'display notification "{text}" with title "IC Recorder"'],
                   check=False, capture_output=True)


def sync(dest: Path, quiet=False) -> list[Path]:
    new = []
    with ICD() as icd:
        for f, m in _select(icd, []):
            p = _save(icd, m, f.name, dest, quiet=quiet)
            if p:
                new.append(p)
                if not quiet:
                    print(f"saved {p}")
    return new


def cmd_sync(args):
    dest = Path(args.dest).expanduser()
    new = sync(dest)
    print(f"{len(new)} new recording(s) copied to {dest}" if new else f"Up to date ({dest})")


def cmd_watch(args):
    """Wait for the recorder, sync it once per plug-in."""
    dest = Path(args.dest).expanduser()
    present = False
    print(f"watching for Sony IC Recorder, syncing to {dest}", flush=True)
    while True:
        dev = find_device()
        if dev is not None and not present:
            present = True
            time.sleep(1.5)       # let the recorder settle into PC LINK mode
            try:
                _notify("Recorder connected, copying new recordings...")
                new = sync(dest, quiet=True)
                msg = f"{len(new)} new recording(s) copied" if new else "No new recordings"
                print(time.strftime("%F %T"), msg, flush=True)
                _notify(msg)
                if new and args.open:
                    subprocess.run(["open", str(dest)], check=False)
            except ICDBusy:
                present = False   # the app has it; sync after the app lets go
            except Exception as e:     # keep the agent alive across unplug mid-copy etc.
                print(time.strftime("%F %T"), "sync failed:", e, flush=True)
                _notify(f"Sync failed: {e}")
                present = False
                time.sleep(5)
        elif dev is None:
            present = False
        time.sleep(2)


def cmd_install_agent(args):
    dest = Path(args.dest).expanduser()
    exe = shutil.which("sonyicd") or sys.argv[0]
    exe = str(Path(exe).resolve())
    log = Path.home() / "Library" / "Logs" / "sonyicd.log"
    plist = {
        "Label": AGENT_LABEL,
        "ProgramArguments": [exe, "watch", "--dest", str(dest)] + (["--open"] if args.open else []),
        "RunAtLoad": True,
        "KeepAlive": True,
        "ProcessType": "Background",
        "StandardOutPath": str(log),
        "StandardErrorPath": str(log),
    }
    AGENT_PLIST.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["launchctl", "bootout", f"gui/{os.getuid()}", str(AGENT_PLIST)],
                   check=False, capture_output=True)
    AGENT_PLIST.write_bytes(plistlib.dumps(plist))
    subprocess.run(["launchctl", "bootstrap", f"gui/{os.getuid()}", str(AGENT_PLIST)], check=True)
    print(f"Installed {AGENT_PLIST}\nRecordings will be copied to {dest} whenever the recorder "
          f"is plugged in.\nLog: {log}")


def cmd_uninstall_agent(args):
    subprocess.run(["launchctl", "bootout", f"gui/{os.getuid()}", str(AGENT_PLIST)],
                   check=False, capture_output=True)
    AGENT_PLIST.unlink(missing_ok=True)
    print("Agent removed.")


def main():
    ap = argparse.ArgumentParser(prog="sonyicd", description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("info", help="show model and folders").set_defaults(fn=cmd_info)
    sub.add_parser("ls", help="list recordings").set_defaults(fn=cmd_ls)
    g = sub.add_parser("get", help="copy recordings: e.g. 'A/2', 'A', or a title (none = all)")
    g.add_argument("which", nargs="*")
    g.add_argument("--dest", default=str(DEFAULT_DEST))
    g.set_defaults(fn=cmd_get)
    s = sub.add_parser("sync", help="copy every recording not yet on this Mac")
    s.add_argument("--dest", default=str(DEFAULT_DEST))
    s.set_defaults(fn=cmd_sync)
    w = sub.add_parser("watch", help="sync automatically whenever the recorder is plugged in")
    w.add_argument("--dest", default=str(DEFAULT_DEST))
    w.add_argument("--open", action="store_true", help="open the folder in Finder after new copies")
    w.set_defaults(fn=cmd_watch)
    i = sub.add_parser("install-agent", help="run 'watch' in the background at login (launchd)")
    i.add_argument("--dest", default=str(DEFAULT_DEST))
    i.add_argument("--open", action="store_true")
    i.set_defaults(fn=cmd_install_agent)
    sub.add_parser("uninstall-agent", help="remove the background agent").set_defaults(fn=cmd_uninstall_agent)
    args = ap.parse_args()
    try:
        args.fn(args)
    except ICDError as e:
        sys.exit(f"error: {e}")
    except KeyboardInterrupt:
        sys.exit(130)
