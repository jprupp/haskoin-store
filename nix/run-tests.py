"""Runs the store's test suite as Nix built it: `nix run .#test` (docs/nix.md, "Running the tests").

    nix run .#test                       every test, in several processes
    nix run .#test -- --jobs 6           with 6 processes at once
    nix run .#test -- --match "/Haskoin.Store.Wire/"
                                         the tests of a path, in one process
    nix run .#test -- --seed 42          the random cases of an earlier run

Any other argument goes to the test program (hspec) of every process.

It does what `haskell-dev test` (of https://github.com/jprupp/tools) does
with the program that Stack built, and splits the tests in the same way,
read from the same haskell-dev.toml: a process for each spec module, and
for each group of the modules of slow-specs; test-jobs processes at once.

The tests read their data by paths relative to the root of the
repository, and some write beside it, so the program runs in a copy of
those files in a working folder under ~/.cache/haskoin-store-test,
removed at the end. Each process has a temporary folder of its own there.
The folder keeps one file between runs, times.json, how long each share
of the tests took, so that the longest start first.

Nix gives it two paths, in the environment: HASKOIN_TEST_PROGRAM, the
test program, and HASKOIN_TEST_DATA, the files that the tests read.
"""

import argparse
import collections
import fnmatch
import json
import os
import queue
import random
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import tomllib

# A line of the listing that is a test: it ends with its result
TEST_LINE = re.compile(r"\[.\](?: \(\d+ms\))?$")
# The last line of a run of the test program
SUMMARY_LINE = re.compile(r"^(\d+) examples?, (\d+) failures?(?:, (\d+) pending)?")
# The colours of hspec, which it may write into a pipe
COLOUR = re.compile(r"\x1b\[[0-9;]*m")
# The lines of the listing that start at the margin and are no spec module
NOT_A_MODULE = re.compile(r"^(Finished in|Randomized with|Failures:|\d+ examples?,)")

# A share of the tests, run by one process: a spec module, or one group of
# a module. `tests` is how many tests the listing counts in it.
Share = collections.namedtuple("Share", ["pattern", "tests"])
# What became of a share: how long its process ran, its exit code, and all
# that it printed
Run = collections.namedtuple("Run", ["share", "seconds", "code", "output"])


def main():
    args, hspec = arguments()
    program = os.environ["HASKOIN_TEST_PROGRAM"]
    data = os.environ["HASKOIN_TEST_DATA"]
    if shutil.which("podman") is None:
        sys.exit(
            "haskoin-store-test: podman is not on the PATH. Most tests start Bitcoin Core, Bitcoin Cash Node\n"
            "and Valkey in rootless Podman containers: install Podman (on Fedora: sudo dnf install podman)."
        )
    with open(os.path.join(data, "haskell-dev.toml"), "rb") as handle:
        settings = tomllib.load(handle)
    cache = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "haskoin-store-test")
    os.makedirs(cache, exist_ok=True)
    work = tempfile.mkdtemp(prefix="run-", dir=cache)
    try:
        root = os.path.join(work, "root")
        copy_writable(data, root)
        seed = args.seed if args.seed is not None else random.randrange(1, 2**31)
        if args.match:
            matches = [word for pattern in args.match for word in ("--match", pattern)]
            command = [program, "--seed", str(seed)] + matches + hspec
            return subprocess.call(command, cwd=root, env=dict(os.environ, TMPDIR=work))
        jobs = args.jobs or min(settings.get("test-jobs", 8), os.cpu_count() or 1)
        times = os.path.join(cache, "times.json")
        return test(program, root, work, settings.get("slow-specs", []), jobs, seed, hspec, times)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def arguments():
    """The options of this script, and the arguments left for the test program"""
    parser = argparse.ArgumentParser(
        prog="nix run .#test --",
        description="Run the test suite of haskoin-store, built by Nix, in several processes.",
        epilog="Any other argument is given to the test program (hspec) in every process.",
    )
    parser.add_argument("--jobs", type=int, metavar="N", help="how many processes run at once")
    parser.add_argument("--seed", type=int, help="the seed of the random cases, the same in every process")
    parser.add_argument(
        "--match",
        action="append",
        default=[],
        metavar="PATTERN",
        help="run the tests of this path in one process, as the --match of the test program",
    )
    args, rest = parser.parse_known_args()
    if args.jobs is not None and args.jobs < 1:
        parser.error("--jobs takes a number of one or more")
    return args, rest


def copy_writable(source, target):
    """Copy the files of the Nix store, which are read-only, and make the copies writable by the user"""
    shutil.copytree(source, target)
    for folder, folders, files in os.walk(target):
        for name in folders + files:
            path = os.path.join(folder, name)
            os.chmod(path, os.stat(path).st_mode | stat.S_IWUSR)
    os.chmod(target, os.stat(target).st_mode | stat.S_IWUSR)


def test(program, root, work, slow, jobs, seed, hspec, times_file):
    """Run every share in several processes, and report as one run. The exit code is 0 when every test passed
    and every test of the listing ran."""
    listing = subprocess.run([program, "--dry-run"], capture_output=True, text=True, cwd=root).stdout
    shares = longest_first(shares_of(listing, slow), last_times(times_file))
    if not shares:
        print("The test program lists no test")
        return 1
    jobs = max(1, min(jobs, len(shares)))
    started = time.time()
    runs = run_in_processes(program, root, work, shares, jobs, seed, hspec)
    remember_times(runs, times_file)
    return report(runs, sum(share.tests for share in shares), time.time() - started, jobs, seed)


def shares_of(listing, slow):
    """The shares to run, from the listing of the test program: a module at the margin, its groups two spaces
    in, and its tests below, each with its result at the end of its line. `slow` holds the patterns of the
    modules to run one group at a time."""
    tests = collections.OrderedDict()  # (module, group) -> number of tests
    loose = set()  # modules with a test outside any group
    module = group = None
    for line in COLOUR.sub("", listing).splitlines():
        if not line.strip() or NOT_A_MODULE.match(line):
            continue
        if not line.startswith(" "):
            module, group = line.strip(), None
        elif TEST_LINE.search(line):
            if group is None:
                loose.add(module)
            tests[(module, group)] = tests.get((module, group), 0) + 1
        elif re.match(r"^  \S", line):
            group = line.strip()
    # A module with a test outside any group is run whole, since no pattern
    # of a group would run that test.
    counts = collections.OrderedDict()  # pattern -> number of tests
    for (module, group), count in tests.items():
        apart = any(fnmatch.fnmatchcase(module, pattern) for pattern in slow) and module not in loose
        pattern = "/%s/%s/" % (module, group) if apart else "/%s/" % module
        counts[pattern] = counts.get(pattern, 0) + count
    return [Share(pattern, count) for pattern, count in counts.items()]


def longest_first(shares, last):
    """The shares in the order to start them: the longest of last time first, and one never timed before all"""
    return sorted(shares, key=lambda share: -last.get(share.pattern, float("inf")))


def last_times(times_file):
    """How long each share took last time, in seconds by pattern"""
    try:
        with open(times_file) as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {}


def remember_times(runs, times_file):
    """Keep how long each share took, for the order of the next run"""
    times = last_times(times_file)
    times.update({run.share.pattern: round(run.seconds, 2) for run in runs})
    try:
        with open(times_file, "w") as handle:
            json.dump(times, handle, indent=0, sort_keys=True)
    except OSError:
        pass  # the order of the next run is a convenience only


def run_in_processes(program, root, work, shares, jobs, seed, hspec):
    """Run the shares, `jobs` processes at once, each taking the next share when it is done with one, and each
    with a temporary folder of its own"""
    waiting = queue.Queue()
    for share in shares:
        waiting.put(share)
    runs = []
    lock = threading.Lock()

    def worker(number):
        own = os.path.join(work, "process%d" % number)
        os.makedirs(own)
        environment = dict(os.environ, TMPDIR=own)
        while True:
            try:
                share = waiting.get_nowait()
            except queue.Empty:
                return
            began = time.time()
            ran = subprocess.run(
                [program, "--seed", str(seed), "--match", share.pattern] + hspec,
                capture_output=True,
                text=True,
                errors="replace",
                cwd=root,
                env=environment,
            )
            with lock:
                runs.append(Run(share, time.time() - began, ran.returncode, ran.stdout + ran.stderr))
                if sys.stdout.isatty():
                    print("\r  %d of %d shares done" % (len(runs), len(shares)), end="", flush=True)

    threads = [threading.Thread(target=worker, args=(number,)) for number in range(jobs)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    if sys.stdout.isatty():
        print("\r" + " " * 40 + "\r", end="")
    return runs


def summary_of(output):
    """The summary line of a run of the test program, matched, or None when the run ended without one"""
    for line in reversed(COLOUR.sub("", output).splitlines()):
        found = SUMMARY_LINE.match(line)
        if found:
            return found
    return None


def report(runs, listed, seconds, jobs, seed):
    """Print the failures, then the totals of the whole run, and give the exit code"""
    examples = failures = pending = 0
    broken = []  # runs that failed, or that ended without a summary
    for run in runs:
        summary = summary_of(run.output)
        if summary:
            examples += int(summary.group(1))
            failures += int(summary.group(2))
            pending += int(summary.group(3) or 0)
        if run.code != 0 or not summary:
            broken.append(run)
    for run in broken:
        print("\n--- %s" % run.share.pattern)
        # the failures come after the listing of the tests that ran
        at = run.output.find("\nFailures:")
        print(run.output[at:].strip() if at >= 0 else run.output.strip())
    slowest = max(runs, key=lambda run: run.seconds)
    print("%d examples, %d failures%s" % (examples, failures, ", %d pending" % pending if pending else ""))
    print(
        "%.0f seconds with %d processes, seed %d. The longest share took %.0f seconds: %s"
        % (seconds, jobs, seed, slowest.seconds, slowest.share.pattern)
    )
    if examples != listed and not broken:
        print(
            "The listing counts %d tests and %d ran: a pattern of this script names its share wrongly"
            % (listed, examples)
        )
        return 1
    if broken:
        print("To run a failure again: nix run .#test -- --seed %d --match PATTERN" % seed)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
