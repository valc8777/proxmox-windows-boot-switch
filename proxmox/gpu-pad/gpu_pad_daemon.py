#!/usr/bin/env python3
"""Listen to the SayoDevice O3C macro pad on the Proxmox host and run GPU handoffs.

  gpu_pad_daemon.py --config /etc/gpu-pad/config.json            run for real
  gpu_pad_daemon.py --config ... --dry-run                       log what would run, run nothing
  gpu_pad_daemon.py --config ... --watch                         print key names, run nothing

Needs python3-evdev (Linux only). The pad is grabbed so its keys never reach the console.
Runs as root so the existing gpu-to-* scripts work. It will only run programs listed in
allowed_programs in the root-owned config file.
"""
import argparse
import logging
import os
import selectors
import sys
import threading
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gpu_pad.core import PadLogic, load_config  # noqa: E402
from gpu_pad.labelpush import ScreenSync, push_labels  # noqa: E402
from gpu_pad.runner import run_command  # noqa: E402

log = logging.getLogger("gpu-pad")


def notify(title, message):
    """Phone alert through ntfy. The URL comes from the NTFY_URL environment variable
    (set in /etc/gpu-pad/env). It is never stored in the repo."""
    url = os.environ.get("NTFY_URL", "").strip()
    if not url:
        return
    try:
        request = urllib.request.Request(url, data=message.encode("utf-8"), method="POST")
        request.add_header("Title", title.encode("ascii", "replace").decode("ascii"))
        urllib.request.urlopen(request, timeout=5).close()
    except Exception as error:  # an alert failure must never stop the pad
        log.warning("notify failed: %s", error)


def key_name(ecodes, code):
    name = ecodes.KEY.get(code) or ecodes.BTN.get(code)
    if isinstance(name, list):
        name = name[0]
    return name or "CODE_%d" % code


def find_devices(evdev, settings):
    found = []
    for path in evdev.list_devices():
        try:
            device = evdev.InputDevice(path)
        except OSError:
            continue
        if settings["device_name"] in device.name and device.info.vendor == settings["vendor_id"]:
            found.append(device)
        else:
            device.close()
    return found


# Exit code the gpu-to-* scripts use for "refused on purpose" (lock held, rental
# active, VM will not stop). Not a crash: the last output line says why.
EXIT_REFUSED = 3


def last_line(text):
    """Last non-empty line of the script output tail, or "" if there is none."""
    for line in reversed((text or "").splitlines()):
        if line.strip():
            return line.strip()
    return ""


def describe_result(name, result):
    """Turn a run_command() result into the (title, message) phone alert."""
    kind = result[0]
    if kind == "done":
        returncode = result[1]
        tail = result[2] if len(result) > 2 else ""
        if returncode == 0:
            return ("GPU pad", "Finished: %s" % name)
        if returncode == EXIT_REFUSED:
            reason = last_line(tail)
            return ("GPU pad", "Refused: %s" % name + (" - %s" % reason if reason else ""))
        return ("GPU pad", "FAILED: %s (exit %d)" % (name, returncode))
    if kind == "dry":
        return ("GPU pad (dry run)", "Would run: %s" % name)
    if kind == "busy":
        return ("GPU pad", "Busy: another handoff is running, %s not started" % name)
    if kind == "refused" and len(result) > 1 and result[1]:
        return ("GPU pad", "FAILED: %s (refused: %s)" % (name, result[1]))
    return ("GPU pad", "FAILED: %s (%s)" % (name, kind))


def run_in_background(command, allowed, settings, dry_run):
    def work():
        notify("GPU pad", "Starting: %s" % command.name)
        log.info("running %s", command.name)
        result = run_command(command.argv, allowed, settings["lock_path"],
                             settings["run_timeout"], dry_run=dry_run)
        log.info("result for %s: %s", command.name, result[0] if result[0] != "done" else result[:2])
        notify(*describe_result(command.name, result))
    threading.Thread(target=work, daemon=True).start()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--watch", action="store_true")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s", stream=sys.stdout)

    import evdev
    from evdev import ecodes

    kwargs, settings = load_config(args.config)
    with open(args.config) as handle:
        import json
        allowed = set(json.load(handle).get("allowed_programs", []))
    state_dir = os.path.dirname(settings["state_path"])
    if state_dir:
        os.makedirs(state_dir, exist_ok=True)
    logic = PadLogic(state_path=None if args.watch else settings["state_path"], **kwargs)
    log.info("started. dry_run=%s watch=%s labels=%s", args.dry_run, args.watch, logic.labels())
    screen_worker = ScreenSync(
        lambda labels: push_labels(labels, settings["screen_x"], settings["screen_y"]),
        enabled=settings["screen_enabled"] and not args.watch)
    screen_worker.request(logic.screen_labels())

    while True:
        devices = find_devices(evdev, settings)
        if not devices:
            time.sleep(5)
            continue
        selector = selectors.DefaultSelector()
        for device in devices:
            if not args.watch:
                try:
                    device.grab()
                except OSError as error:
                    log.warning("could not grab %s: %s", device.path, error)
            selector.register(device, selectors.EVENT_READ)
        log.info("listening on %s", [d.path for d in devices])
        screen_worker.request(logic.screen_labels())
        try:
            while True:
                for selected, _ in selector.select():
                    for event in selected.fileobj.read():
                        if event.type != ecodes.EV_KEY or event.value != 1:
                            continue
                        key = key_name(ecodes, event.code)
                        if args.watch:
                            print("key:", key, flush=True)
                            continue
                        if key in logic.slots and not screen_worker.in_sync():
                            log.info("screen is updating, ignoring %s (press again in a moment)", key)
                            continue
                        outcome = logic.handle(key)
                        kind = outcome[0]
                        if kind == "shift":
                            log.info("knob: offset %d, keys now: %s", outcome[1], outcome[2])
                            notify("GPU pad", "Keys now: " + " | ".join(outcome[2]))
                            screen_worker.request(logic.screen_labels())
                        elif kind == "armed":
                            log.info("armed %s, press again within %.0fs", outcome[1].name, outcome[2])
                            notify("GPU pad", "Press again to confirm: %s" % outcome[1].name)
                        elif kind == "run":
                            run_in_background(outcome[1], allowed, settings, args.dry_run)
                        elif kind == "cooldown":
                            log.info("cooldown, %.0fs left", outcome[1])
                        elif kind == "empty":
                            log.info("slot %d is empty", outcome[1])
        except OSError as error:
            log.warning("device error (%s), rescanning", error)
        finally:
            for device in devices:
                try:
                    device.close()
                except OSError:
                    pass
            selector.close()
        time.sleep(2)


if __name__ == "__main__":
    main()
