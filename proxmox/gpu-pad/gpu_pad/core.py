"""Pure logic for the GPU macro pad. No hardware, no subprocess, no network.

Slots are the pad's keys. The knob slides the command list one key to the right
or left. A command with confirm=True needs a second press of the same command
within a short window. A cooldown stops a repeat right after a run.
"""
import json
import os
import tempfile
import time

EMPTY_NAME = "(empty)"


class Command:
    def __init__(self, name, argv=None, confirm=True, label=None):
        self.name = name
        self.argv = list(argv) if argv else None
        self.confirm = bool(confirm)
        self.label = label

    @property
    def screen_label(self):
        """Short text for the pad's screen. Empty for an empty slot."""
        if self.is_empty:
            return ""
        if self.label:
            return self.label
        return self.name.split()[-1][:6].upper()

    @property
    def is_empty(self):
        return self.argv is None


class PadLogic:
    def __init__(self, slots, knob_left, knob_right, commands,
                 confirm_window=3.0, cooldown=30.0, state_path=None, clock=time.monotonic):
        if not slots:
            raise ValueError("need at least one slot key")
        if not commands:
            raise ValueError("need at least one command")
        keys = list(slots) + [knob_left, knob_right]
        if len(set(keys)) != len(keys):
            raise ValueError("slot and knob keys must all be different")
        self.slots = list(slots)
        self.knob_left = knob_left
        self.knob_right = knob_right
        cmds = list(commands)
        while len(cmds) < len(self.slots):
            cmds.append(Command(EMPTY_NAME))
        names = [c.name for c in cmds if not c.is_empty]
        if len(set(names)) != len(names):
            raise ValueError("command names must be unique")
        self.commands = cmds
        self.confirm_window = float(confirm_window)
        self.cooldown = float(cooldown)
        self.state_path = state_path
        self.clock = clock
        self.offset = 0
        self._armed = None          # (command name, expiry)
        self._last_run = None
        self._load()

    # ---- state ----
    def _load(self):
        if not self.state_path or not os.path.exists(self.state_path):
            return
        try:
            with open(self.state_path) as handle:
                value = int(json.load(handle)["offset"])
            self.offset = value % len(self.commands)
        except (OSError, ValueError, KeyError, TypeError):
            self.offset = 0

    def _save(self):
        if not self.state_path:
            return
        directory = os.path.dirname(self.state_path) or "."
        fd, tmp = tempfile.mkstemp(dir=directory)
        try:
            with os.fdopen(fd, "w") as handle:
                json.dump({"offset": self.offset}, handle)
            os.replace(tmp, self.state_path)
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass

    # ---- mapping ----
    def command_for_slot(self, index):
        return self.commands[(index - self.offset) % len(self.commands)]

    def labels(self):
        """What each slot does right now, left to right."""
        return [self.command_for_slot(i).name for i in range(len(self.slots))]

    def screen_labels(self):
        """Short screen text for each slot right now, left to right ("" for an empty slot)."""
        return [self.command_for_slot(i).screen_label for i in range(len(self.slots))]

    # ---- events ----
    def handle(self, key):
        """Handle one key-down event. Returns a tuple:
        ("ignore",) | ("shift", offset, labels) | ("armed", command, seconds)
        | ("run", command) | ("cooldown", seconds_left) | ("empty", slot_index)
        """
        now = self.clock()
        if key == self.knob_right or key == self.knob_left:
            step = 1 if key == self.knob_right else -1
            self.offset = (self.offset + step) % len(self.commands)
            self._armed = None
            self._save()
            return ("shift", self.offset, self.labels())
        if key not in self.slots:
            return ("ignore",)
        index = self.slots.index(key)
        command = self.command_for_slot(index)
        if command.is_empty:
            self._armed = None
            return ("empty", index)
        if command.confirm:
            armed = self._armed
            if not (armed and armed[0] == command.name and now <= armed[1]):
                self._armed = (command.name, now + self.confirm_window)
                return ("armed", command, self.confirm_window)
            self._armed = None
        left = self._cooldown_left(now)
        if left > 0:
            return ("cooldown", left)
        self._last_run = now
        return ("run", command)

    def _cooldown_left(self, now):
        if self._last_run is None:
            return 0.0
        return max(0.0, self.cooldown - (now - self._last_run))


def load_config(path):
    """Read the JSON config and return (PadLogic kwargs, settings)."""
    with open(path) as handle:
        raw = json.load(handle)
    allowed = set(raw.get("allowed_programs", []))
    commands = []
    for item in raw["commands"]:
        argv = item.get("argv")
        if argv:
            if not os.path.isabs(argv[0]):
                raise ValueError("command program must be an absolute path: %s" % item["name"])
            if argv[0] not in allowed:
                raise ValueError("program not in allowed_programs: %s" % argv[0])
        commands.append(Command(item["name"], argv, item.get("confirm", True), item.get("label")))
    logic_kwargs = dict(
        slots=raw["keys"]["slots"],
        knob_left=raw["keys"]["knob_left"],
        knob_right=raw["keys"]["knob_right"],
        commands=commands,
        confirm_window=raw.get("confirm_window_seconds", 3.0),
        cooldown=raw.get("cooldown_seconds", 30.0),
    )
    settings = dict(
        device_name=raw.get("device_name", "SayoDevice O3C"),
        vendor_id=raw.get("vendor_id", 32905),
        run_timeout=raw.get("run_timeout_seconds", 1800),
        state_path=raw.get("state_path", "/var/lib/gpu-pad/state.json"),
        lock_path=raw.get("lock_path", "/run/gpu-pad.lock"),
        screen_enabled=bool(raw.get("screen", {}).get("enabled", False)),
        screen_y=int(raw.get("screen", {}).get("y", 40)),
        screen_x=list(raw.get("screen", {}).get("x", [4, 56, 108])),
    )
    return logic_kwargs, settings
