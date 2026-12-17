"""The base images of package-vm and coreos-vm (spec of the distribution packages, "Tests"): one cloud image for
each target of packaging/targets, and the Fedora CoreOS image of the stable stream.

Debian: the generic cloud image (trixie: the release's "latest" folder; forky and sid: the daily ones). Ubuntu:
the two images of suite-bases (the LTS is resolute, the latest regular is stonking); the line must still be that
release, or the run stops. Fedora: 45 is the line of suite-bases; rawhide is the newest of its development
folder. Every image is verified against the checksum the distribution publishes (vm.fetch_image). Fedora CoreOS:
the stable stream's metadata names the image and its checksums, verified before and after the decompression.
"""

import hashlib
import re
import subprocess
from pathlib import Path

from bases import read_table
from vm import Distro, file_hash, log

TARGETS = Path(__file__).resolve().parents[2] / "packaging" / "targets"
DEBIAN = "https://cloud.debian.org/images/cloud"
RAWHIDE = "https://dl.fedoraproject.org/pub/fedora/linux/development/rawhide/Cloud/x86_64/images/"
STREAM = "https://builds.coreos.fedoraproject.org/streams/stable.json"


def targets():
    """packaging/targets as {name: (family, release)}."""
    found = {}
    for line in TARGETS.read_text().splitlines():
        words = line.split()
        if words and not line.startswith("#"):
            found[words[0]] = (words[1], words[3])
    return found


def listing(url):
    return subprocess.run(["curl", "-sSfL", "--max-time", "60", url], check=True, capture_output=True,
                          text=True).stdout


def distro_of(target):
    """The Distro (vm.py) of a target of packaging/targets."""
    known = targets()
    if target not in known:
        raise SystemExit(f"package-vm: {target} is not in packaging/targets ({' '.join(known)})")
    family, release = known[target]
    if family == "debian":
        number = {"trixie": "13", "forky": "14", "sid": "sid"}[target]
        folder = f"{DEBIAN}/{target}/" + ("latest" if target == "trixie" else "daily/latest")
        name = f"debian-{number}-generic-amd64" + ("" if target == "trixie" else "-daily") + ".qcow2"
        return Distro(target, f"Debian {target}", f"{folder}/{name}", f"{folder}/SHA512SUMS", "sha512", True)
    if family == "ubuntu":
        base = read_table()["ubuntu-lts" if target == "resolute" else "ubuntu-latest"]
        if f"/{target}/" not in base.url:
            raise SystemExit(f"package-vm: suite-bases has moved on: its Ubuntu line is not {target}")
        return Distro(target, f"Ubuntu {base.version} {target}", base.url, base.sums, base.algo, True)
    if target == "fedora45":
        base = read_table()["fedora"]
        if base.version != "45":
            raise SystemExit("package-vm: suite-bases has moved on: its Fedora line is not 45")
        return Distro(target, "Fedora 45", base.url, base.sums, base.algo, False)
    names = re.findall(r'href="(Fedora-Cloud-Base-Generic-Rawhide-[^"]+\.qcow2)"', listing(RAWHIDE))
    sums = re.findall(r'href="(Fedora-Cloud-images-Rawhide-[^"]*CHECKSUM)"', listing(RAWHIDE))
    if not names or not sums:
        raise SystemExit(f"package-vm: no rawhide image or checksums listed at {RAWHIDE}")
    return Distro(target, "Fedora rawhide", RAWHIDE + names[-1], RAWHIDE + sums[-1], "sha256", False)


def coreos_image(cache):
    """The qcow2 image of Fedora CoreOS's stable stream, decompressed, in CACHE/images; returns (path,
    version). A cached one is used while its checksum is the stream's."""
    import json
    stream = json.loads(listing(STREAM))
    art = stream["architectures"]["x86_64"]["artifacts"]["qemu"]
    disk = art["formats"]["qcow2.xz"]["disk"]
    images = cache / "images"
    images.mkdir(parents=True, exist_ok=True)
    plain = images / disk["location"].rsplit("/", 1)[1].removesuffix(".xz")
    if plain.exists() and file_hash(plain, "sha256") == disk["uncompressed-sha256"]:
        log(f"image {plain.name}: cached, sha256 as published")
        return plain, art["release"]
    packed = images / (plain.name + ".xz")
    log(f"downloading {disk['location']}")
    part = packed.with_suffix(".part")
    subprocess.run(["curl", "-sSfL", "--retry", "5", "--retry-all-errors", "-C", "-", "-o", str(part),
                    disk["location"]], check=True)
    if file_hash(part, "sha256") != disk["sha256"]:
        part.unlink()
        raise RuntimeError(f"{packed.name}: sha256 is not the stream's")
    part.rename(packed)
    subprocess.run(["xz", "-dkf", str(packed)], check=True)
    packed.unlink()
    if file_hash(plain, "sha256") != disk["uncompressed-sha256"]:
        plain.unlink()
        raise RuntimeError(f"{plain.name}: sha256 after decompression is not the stream's")
    log(f"image {plain.name}: sha256 as published")
    return plain, art["release"]
