"""Push the key labels to the pad's screens (main and sleep). Unsaved, so a replug clears them.

Uses gpu_pad.screen, which can only write free layers 8 to 15 as text or empty layers and never
saves. A failure here is logged and returned, never raised: the keys must keep working without a screen.
"""
import logging
import threading
import time

from gpu_pad import screen

log = logging.getLogger("gpu-pad")
FIRST_LAYER = 8


def push_labels(labels, xs, y, pad_factory=screen.Pad):
    """Write one text layer per slot (an empty layer for a blank label). Returns True on success."""
    if len(labels) > len(xs) or FIRST_LAYER + len(labels) > FIRST_LAYER + len(screen.FREE_LAYERS):
        log.warning("screen: %d labels but only %d positions, extra labels not shown", len(labels), len(xs))
        labels = labels[:len(xs)]
    try:
        pad = pad_factory()
    except (screen.ScreenError, OSError) as error:
        log.warning("screen: pad not available (%s)", error)
        return False
    try:
        title_type, title = pad.read_layer("main", 1)
        if title_type != screen.TYPE_TEXT:
            log.warning("screen: main layer 1 is not a text layer, not writing labels")
            return False
        for name in sorted(screen.SCREENS):
            for slot, (label, x) in enumerate(zip(labels, xs)):
                layer = FIRST_LAYER + slot
                if label:
                    data = screen.text_layer(title, x, y, label[:screen.TEXT_MAX])
                    pad.write_layer(name, layer, screen.TYPE_TEXT, data)
                else:
                    pad.write_layer(name, layer, screen.TYPE_NULL, bytes(screen.DATA_LEN))
        log.info("screen: labels set to %s", labels)
        return True
    except (screen.ScreenError, OSError, ValueError) as error:
        log.warning("screen: could not set labels (%s)", error)
        return False
    finally:
        try:
            pad.close()
        except OSError:
            pass


class ScreenSync:
    """Keeps the screen current in the background and says whether it matches the keys right now.

    request(labels) after every change; in_sync() is False from the request until those labels are on
    the pad. If the pad cannot be updated after all attempts the screen is marked degraded and in_sync()
    returns True again, so a broken screen can never lock the keys out (a warning is logged).
    """

    def __init__(self, push, enabled=True, settle=0.3, attempts=3, retry_delay=1.0, sleep=time.sleep):
        self._push, self.enabled = push, enabled
        self._settle, self._attempts, self._retry_delay, self._sleep = settle, attempts, retry_delay, sleep
        self._lock = threading.Lock()
        self._wake = threading.Event()
        self._synced = threading.Event()
        self._labels = None
        self._requested = 0
        self._shown = 0
        self._degraded = False
        if enabled:
            threading.Thread(target=self._loop, daemon=True).start()

    def request(self, labels):
        if not self.enabled:
            return
        with self._lock:
            self._labels = list(labels)
            self._requested += 1
            self._degraded = False
            self._synced.clear()
        self._wake.set()

    def in_sync(self):
        if not self.enabled:
            return True
        with self._lock:
            return self._degraded or self._shown >= self._requested

    def wait_synced(self, timeout):
        return self._synced.wait(timeout)

    def _loop(self):
        while True:
            self._wake.wait()
            self._sleep(self._settle)      # let a burst of knob turns settle, then draw the latest
            self._wake.clear()
            with self._lock:
                labels, generation = self._labels, self._requested
            ok = False
            for attempt in range(self._attempts):
                ok = self._push(labels)
                if ok:
                    break
                if attempt + 1 < self._attempts:
                    self._sleep(self._retry_delay)
            with self._lock:
                if ok:
                    self._shown = max(self._shown, generation)
                elif generation == self._requested:
                    self._degraded = True
                    log.warning("screen: could not update after %d tries; keys stay active", self._attempts)
                if self._degraded or self._shown >= self._requested:
                    self._synced.set()
