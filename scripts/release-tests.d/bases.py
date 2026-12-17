"""The bases of the VM tests (suite-bases, the table), and the check that they
are the current releases of Fedora and Ubuntu.

The table has one line a role: fedora (the newest Fedora), ubuntu-lts (the
newest Ubuntu LTS) and ubuntu-latest (the newest Ubuntu that is not an LTS).
A line is behind when the distribution has published a later release of its
role. Ubuntu's list is https://changelogs.ubuntu.com/meta-release, in which
a release counts once its date has passed; Fedora's is
https://fedoraproject.org/releases.json, in which a release is stable when
its version is a number alone ("45 Beta" is not).

Nothing here guesses a result: a list that cannot be read, or that holds no
release, is an error, never a pass. The parsing is of text, so that the
tests (test_bases.py) read saved samples with no network.
"""

import json
import re
import sys
import urllib.request
from dataclasses import dataclass
from datetime import date
from pathlib import Path

TABLE = Path(__file__).with_name("suite-bases")
ROLES = ("fedora", "ubuntu-lts", "ubuntu-latest")
UBUNTU_LIST = "https://changelogs.ubuntu.com/meta-release"
FEDORA_LIST = "https://fedoraproject.org/releases.json"
# The rolling distributions: one address, the newest image there, its checksum published beside it. No version
# to follow, so nothing for check-bases to compare: vm.py makes a Distro of each, verified as every image is.
APPLIANCES = "https://download.opensuse.org/tumbleweed/appliances/"
ROLLING = {
    "tumbleweed": ("openSUSE Tumbleweed", "openSUSE-Tumbleweed-Minimal-VM.x86_64-Cloud.qcow2"),
    # the image with no container tools: Podman is not in it, which is what microos-vm needs
    "microos": ("openSUSE MicroOS", "openSUSE-MicroOS.x86_64-kvm-and-xen.qcow2"),
}
MONTHS = {m: i for i, m in enumerate("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split(), 1)}


class BasesError(Exception):
    pass


@dataclass
class Base:
    role: str
    version: str
    algo: str
    url: str
    sums: str
    line: int


def read_table(path=TABLE):
    """The table as {role: Base}; a line that is not of five fields, a role
    unknown or repeated, or one missing, is an error."""
    bases = {}
    for number, text in enumerate(Path(path).read_text().splitlines(), 1):
        text = text.strip()
        if not text or text.startswith("#"):
            continue
        fields = text.split()
        if len(fields) != 5:
            raise BasesError(f"{path} line {number}: role version hash image-URL checksums-URL, not: {text}")
        role = fields[0]
        if role not in ROLES:
            raise BasesError(f"{path} line {number}: no role {role} (roles: {' '.join(ROLES)})")
        if role in bases:
            raise BasesError(f"{path} line {number}: the role {role} is there already")
        if not re.fullmatch(r"\d+(\.\d+)?", fields[1]):
            raise BasesError(f"{path} line {number}: version {fields[1]} is not a number like 45 or 26.04")
        bases[role] = Base(role, *fields[1:], number)
    missing = [r for r in ROLES if r not in bases]
    if missing:
        raise BasesError(f"{path}: no line for {' '.join(missing)}")
    return bases


def version_key(version):
    return tuple(int(p) for p in version.split("."))


def name_of(role, version):
    return {"fedora": f"Fedora {version}", "ubuntu-lts": f"Ubuntu {version} LTS"}.get(role, f"Ubuntu {version}")


def parse_meta_release(text, today):
    """The newest released LTS and the newest released regular Ubuntu of
    Ubuntu's meta-release, as {"ubuntu-lts": (version, codename),
    "ubuntu-latest": (version, codename)}: only releases whose date is
    today or before."""
    found = {}
    for block in re.split(r"\n\s*\n", text.strip()):
        fields = dict(re.findall(r"^([A-Za-z-]+): *(.*)$", block, re.M))
        if "Dist" not in fields:
            continue
        for needed in ("Version", "Date"):
            if needed not in fields:
                raise BasesError(f"meta-release: the release {fields['Dist']} has no {needed}")
        v = re.match(r"(\d+\.\d+)", fields["Version"])
        d = re.search(r"(\d{1,2}) ([A-Za-z]+) (\d{4})", fields["Date"])
        if not v or not d or d.group(2)[:3] not in MONTHS:
            raise BasesError(f"meta-release: cannot read the release {fields['Dist']}: "
                             f"{fields['Version']}, {fields['Date']}")
        if date(int(d.group(3)), MONTHS[d.group(2)[:3]], int(d.group(1))) > today:
            continue
        role = "ubuntu-lts" if "LTS" in fields["Version"] else "ubuntu-latest"
        if role not in found or version_key(v.group(1)) > version_key(found[role][0]):
            found[role] = (v.group(1), fields["Dist"])
    for role in ("ubuntu-lts", "ubuntu-latest"):
        if role not in found:
            raise BasesError(f"meta-release: no released {role} in the list, which is not what it is: "
                             "the list or this reader is wrong")
    return found


def fedora_entries(text):
    try:
        entries = json.loads(text)
        return [e for e in entries if isinstance(e, dict)]
    except (ValueError, TypeError) as e:
        raise BasesError(f"releases.json: not a list of releases: {e}") from e


def parse_fedora_stable(text):
    """The newest stable release of releases.json, as the number text."""
    versions = {e.get("version", "") for e in fedora_entries(text)}
    stable = [v for v in versions if re.fullmatch(r"\d+", v)]
    if not stable:
        raise BasesError("releases.json: no stable release in it")
    return str(max(int(v) for v in stable))


def fedora_image(text, version):
    """The (image URL, checksums URL) of the Generic cloud image of x86_64
    that releases.json lists for this version, or None. The checksums file is
    named as Fedora names it, beside the image."""
    for e in fedora_entries(text):
        link = e.get("link", "")
        m = re.fullmatch(r"(.*/)Fedora-Cloud-Base-Generic-(\d+)-([\d.]+)\.x86_64\.qcow2", link)
        if e.get("version") == version and e.get("variant") == "Cloud" and e.get("arch") == "x86_64" and m:
            return link, f"{m.group(1)}Fedora-Cloud-{m.group(2)}-{m.group(3)}-x86_64-CHECKSUM"
    return None


def ubuntu_image(version, codename):
    base = f"https://cloud-images.ubuntu.com/releases/{codename}/release/"
    return f"{base}ubuntu-{version}-server-cloudimg-amd64.img", f"{base}SHA256SUMS"


def behind(table, ubuntu_text, fedora_text, today, exists):
    """The lines of the table that are behind, each as a text that says what
    to change; empty when the table is current. exists(URL) says whether a
    URL can be fetched, to see whether a new release has its cloud image."""
    ubuntu = parse_meta_release(ubuntu_text, today)
    current = {"fedora": (parse_fedora_stable(fedora_text), None), **ubuntu}
    problems = []
    for role in ROLES:
        base = table[role]
        version, codename = current[role]
        if version_key(base.version) >= version_key(version):
            continue
        where = f"scripts/release-tests.d/suite-bases line {base.line}"
        source = "fedoraproject.org/releases.json" if role == "fedora" else "changelogs.ubuntu.com/meta-release"
        head = (f"{where} ({role}): {name_of(role, base.version)} is the table's, "
                f"{name_of(role, version)} is the newest release ({source})")
        image = fedora_image(fedora_text, version) if role == "fedora" else ubuntu_image(version, codename)
        if image and all(exists(u) for u in image):
            problems.append(f"{head}. Change the line to:\n  {role} {version} {base.algo} {image[0]} {image[1]}\n"
                            f"and run the VM tests of {vm_name(role)} (scripts/release-tests list).")
        else:
            problems.append(f"{head}, but it has no cloud image yet"
                            + (f" at {image[0]}" if image else "")
                            + f": change the line when the image is there, then run scripts/release-tests "
                              f"the VM tests of {vm_name(role)}.")
    return problems


def vm_name(role):
    return {"fedora": "fedora", "ubuntu-lts": "ubuntu", "ubuntu-latest": "ubuntu-latest"}[role]


def fetch(url, method="GET", timeout=30):
    request = urllib.request.Request(url, method=method, headers={"User-Agent": "haskoin-store-check-bases"})
    with urllib.request.urlopen(request, timeout=timeout) as answer:
        return answer.read().decode("utf-8") if method == "GET" else ""


def url_exists(url):
    try:
        fetch(url, "HEAD")
        return True
    except (OSError, ValueError):
        return False


def main(argv):
    """scripts/check-bases: 0 when the table is current, 1 when a line is
    behind or the lists cannot be read, 2 for a wrong option."""
    import argparse
    p = argparse.ArgumentParser(prog="check-bases", description=__doc__.split("\n\n")[0])
    p.add_argument("--table", default=str(TABLE))
    p.add_argument("--today", help="YYYY-MM-DD, for a test; the day by default")
    p.add_argument("--ubuntu-file", help="a saved meta-release, not the network's")
    p.add_argument("--fedora-file", help="a saved releases.json, not the network's")
    args = p.parse_args(argv)
    try:
        table = read_table(args.table)
        today = date.fromisoformat(args.today) if args.today else date.today()
        ubuntu = Path(args.ubuntu_file).read_text() if args.ubuntu_file else fetch(UBUNTU_LIST)
        fedora = Path(args.fedora_file).read_text() if args.fedora_file else fetch(FEDORA_LIST)
        problems = behind(table, ubuntu, fedora, today, url_exists)
    except (OSError, ValueError, BasesError) as e:
        print(f"check-bases: no check was made, and the release must not go on as if one was: {e}",
              file=sys.stderr)
        return 1
    for text in problems:
        print(f"check-bases: {text}", file=sys.stderr)
    if problems:
        return 1
    print("check-bases: the table is current: " + ", ".join(name_of(r, table[r].version) for r in ROLES))
    return 0
