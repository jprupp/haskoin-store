"""A list of checks run in order, each timed, and the summary of them.

A check is a function that raises an exception when it fails. After a
failure the rest are not run, since each builds on the one before, and the
summary shows them as skipped; unless the checks are independent
(stop=False).
"""

import time
import traceback


def log(message):
    print(message, flush=True)


def minutes(seconds):
    return f"{int(seconds // 60)}:{int(seconds % 60):02d}"


class Checks:
    def __init__(self, title, on_failure=None, stop=True):
        self.title = title
        self.stop = stop
        self.rows = []
        self.failed = False
        self.notes = []
        # called once, after the first failure, to print what helps to see why
        self.on_failure = on_failure
        self.start = time.monotonic()

    def run(self, name, fn, *args):
        if self.failed and self.stop:
            self.rows.append((name, "skipped", None, ""))
            return None
        log(f"\n== {name}")
        start = time.monotonic()
        try:
            result = fn(*args)
        except Exception as e:  # a failed check, whatever its kind
            took = time.monotonic() - start
            self.rows.append((name, "FAILED", took, str(e).splitlines()[0] if str(e) else type(e).__name__))
            log(f"FAILED after {minutes(took)}: {e}")
            traceback.print_exc()
            self.failed = True
            if self.on_failure is not None:
                try:
                    self.on_failure()
                except Exception as d:
                    log(f"(the diagnostics failed too: {d})")
            return None
        took = time.monotonic() - start
        self.rows.append((name, "ok", took, ""))
        log(f"ok, {minutes(took)}")
        return result

    def note(self, text):
        self.notes.append(text)
        log(f"note: {text}")

    def summary(self):
        width = max((len(r[0]) for r in self.rows), default=10)
        lines = [f"\n{self.title}", "-" * len(self.title)]
        for name, status, took, why in self.rows:
            t = minutes(took) if took is not None else "-"
            lines.append(f"  {name:<{width}}  {status:<7}  {t:>6}  {why}".rstrip())
        lines.append(f"  {'total':<{width}}  {'':<7}  {minutes(time.monotonic() - self.start):>6}")
        for n in self.notes:
            lines.append(f"  note: {n}")
        return "\n".join(lines)
