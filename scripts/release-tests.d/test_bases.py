"""Tests of bases.py and of scripts/check-bases, on saved samples of
Ubuntu's meta-release and Fedora's releases.json (samples/), with no network:

    python3 scripts/release-tests.d/test_bases.py
"""

import json
import subprocess
import sys
import tempfile
import unittest
from datetime import date
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import bases  # noqa: E402

UBUNTU = (HERE / "samples/meta-release").read_text()
FEDORA = (HERE / "samples/releases.json").read_text()
TODAY = date(2026, 12, 11)

# The release of April 2027, as the lists will show it
UBUNTU_27_04 = UBUNTU + """
Dist: zesty2
Name: Next Numbat
Version: 27.04
Date: Thu, 22 April 2027 00:27:04 UTC
Supported: 1
Description: This is the 27.04 release
"""
UBUNTU_28_04_LTS = UBUNTU_27_04 + """
Dist: lts28
Name: Next LTS
Version: 28.04 LTS
Date: Thu, 20 April 2028 00:28:04 UTC
Supported: 1
Description: This is the 28.04 LTS release
"""


def fedora_with(version, image=True, beta=False):
    entries = json.loads(FEDORA)
    new = f"{version} Beta" if beta else version
    base = f"https://dl.fedoraproject.org/pub/fedora/linux/releases/{version}/Cloud/x86_64/images/"
    entries.append({"version": new, "arch": "x86_64", "variant": "Cloud", "subvariant": "Cloud_Base",
                    "link": base + (f"Fedora-Cloud-Base-Generic-{version}-1.2.x86_64.qcow2" if image
                                    else f"Fedora-Cloud-Base-AmazonEC2-{version}-1.2.x86_64.raw.xz")})
    return json.dumps(entries)


class Reading(unittest.TestCase):
    def test_the_table_of_the_repository(self):
        table = bases.read_table()
        self.assertEqual(list(table), list(bases.ROLES))
        self.assertEqual(table["ubuntu-lts"].version, "26.04")
        for base in table.values():
            self.assertTrue(base.url.startswith("https://") and base.sums.startswith("https://"))

    def test_a_table_that_is_wrong(self):
        for text, words in (("fedora 45 sha256 a\n", "role version hash"),
                            ("debian 13 sha256 a b\n", "no role debian"),
                            ("fedora 45 sha256 a b\nfedora 46 sha256 a b\n", "there already"),
                            ("fedora x sha256 a b\n", "is not a number"),
                            ("fedora 45 sha256 a b\n", "no line for ubuntu-lts ubuntu-latest")):
            with tempfile.NamedTemporaryFile("w", suffix=".table") as f:
                f.write(text)
                f.flush()
                with self.assertRaises(bases.BasesError) as caught:
                    bases.read_table(f.name)
                self.assertIn(words, str(caught.exception))

    def test_ubuntu_only_released_releases(self):
        self.assertEqual(bases.parse_meta_release(UBUNTU, TODAY),
                         {"ubuntu-lts": ("26.04", "resolute"), "ubuntu-latest": ("26.10", "stonking")})
        # before 26.10's day, 25.10 is the regular one; the day itself counts
        self.assertEqual(bases.parse_meta_release(UBUNTU, date(2026, 10, 14))["ubuntu-latest"][0], "25.10")
        self.assertEqual(bases.parse_meta_release(UBUNTU, date(2026, 10, 15))["ubuntu-latest"][0], "26.10")
        self.assertEqual(bases.parse_meta_release(UBUNTU_28_04_LTS, date(2028, 5, 1)),
                         {"ubuntu-lts": ("28.04", "lts28"), "ubuntu-latest": ("27.04", "zesty2")})

    def test_ubuntu_a_list_that_is_not_one(self):
        for text in ("", "nothing here", UBUNTU.split("\n\n")[0]):
            with self.assertRaises(bases.BasesError):
                bases.parse_meta_release(text, TODAY)
        with self.assertRaises(bases.BasesError):
            bases.parse_meta_release("Dist: x\nVersion: 26.04 LTS\nDate: soon\n", TODAY)

    def test_fedora_stable_is_a_number_alone(self):
        self.assertEqual(bases.parse_fedora_stable(FEDORA), "45")
        self.assertEqual(bases.parse_fedora_stable(fedora_with("46", beta=True)), "45")
        self.assertEqual(bases.parse_fedora_stable(fedora_with("46")), "46")
        for text in ("", "{}", "[]", '[{"version": "46 Beta"}]'):
            with self.assertRaises(bases.BasesError):
                bases.parse_fedora_stable(text)

    def test_fedora_image(self):
        image, sums = bases.fedora_image(fedora_with("46"), "46")
        self.assertTrue(image.endswith("/46/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-46-1.2.x86_64.qcow2"))
        self.assertTrue(sums.endswith("/46/Cloud/x86_64/images/Fedora-Cloud-46-1.2-x86_64-CHECKSUM"))
        self.assertIsNone(bases.fedora_image(fedora_with("46", image=False), "46"))
        self.assertIsNotNone(bases.fedora_image(FEDORA, "45"))


class Behind(unittest.TestCase):
    table = bases.read_table()

    def behind(self, ubuntu=UBUNTU, fedora=FEDORA, today=TODAY, exists=lambda url: True):
        return bases.behind(self.table, ubuntu, fedora, today, exists)

    def test_current(self):
        self.assertEqual(self.behind(), [])

    def test_the_table_ahead_is_not_behind(self):
        self.assertEqual(self.behind(today=date(2026, 4, 1)), [])

    def test_a_new_ubuntu_and_a_new_fedora(self):
        problems = self.behind(ubuntu=UBUNTU_27_04, fedora=fedora_with("46"), today=date(2027, 5, 1))
        self.assertEqual(len(problems), 2)
        fedora, ubuntu = problems
        self.assertIn("suite-bases line", fedora)
        self.assertIn("(fedora): Fedora 45 is the table's, Fedora 46 is the newest", fedora)
        self.assertIn("\n  fedora 46 sha256 https://dl.fedoraproject.org/", fedora)
        self.assertIn("VM tests of fedora", fedora)
        self.assertIn("(ubuntu-latest): Ubuntu 26.10 is the table's, Ubuntu 27.04 is the newest", ubuntu)
        self.assertIn("\n  ubuntu-latest 27.04 sha256 https://cloud-images.ubuntu.com/releases/zesty2/release/"
                      "ubuntu-27.04-server-cloudimg-amd64.img https://cloud-images.ubuntu.com/releases/zesty2/"
                      "release/SHA256SUMS", ubuntu)
        self.assertIn("VM tests of ubuntu-latest", ubuntu)

    def test_the_lts_and_the_regular_move_together(self):
        problems = self.behind(ubuntu=UBUNTU_28_04_LTS, today=date(2028, 5, 1))
        self.assertEqual([p.split(" ")[3] for p in problems], ["(ubuntu-lts):", "(ubuntu-latest):"])
        self.assertIn("Ubuntu 28.04 LTS is the newest", problems[0])

    def test_no_cloud_image_yet_is_said(self):
        problems = self.behind(ubuntu=UBUNTU_27_04, today=date(2027, 5, 1), exists=lambda url: False)
        self.assertEqual(len(problems), 1)
        self.assertIn("no cloud image yet at https://cloud-images.ubuntu.com/releases/zesty2/", problems[0])
        self.assertNotIn("Change the line to", problems[0])
        # Fedora 46 stable, its list with no Generic cloud image of it
        problems = self.behind(fedora=fedora_with("46", image=False))
        self.assertEqual(len(problems), 1)
        self.assertIn("Fedora 46 is the newest release", problems[0])
        self.assertIn("has no cloud image yet", problems[0])


class Script(unittest.TestCase):
    def run_script(self, *args):
        return subprocess.run([sys.executable, str(HERE.parent / "check-bases"), *args], capture_output=True,
                              text=True)

    def files(self, ubuntu=HERE / "samples/meta-release", fedora=HERE / "samples/releases.json"):
        return ["--ubuntu-file", str(ubuntu), "--fedora-file", str(fedora)]

    def test_current(self):
        done = self.run_script("--today", "2026-12-11", *self.files())
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("current: Fedora 45, Ubuntu 26.04 LTS, Ubuntu 26.10", done.stdout)

    def test_behind_stops(self):
        with tempfile.TemporaryDirectory() as d:
            ubuntu = Path(d) / "meta-release"
            ubuntu.write_text(UBUNTU_27_04)
            done = self.run_script("--today", "2027-05-01", *self.files(ubuntu=ubuntu))
        self.assertEqual(done.returncode, 1)
        self.assertIn("Ubuntu 27.04 is the newest", done.stderr)

    def test_no_list_is_a_failure_not_a_pass(self):
        done = self.run_script("--ubuntu-file", "/nonexistent/meta-release", "--fedora-file",
                               str(HERE / "samples/releases.json"))
        self.assertEqual(done.returncode, 1)
        self.assertIn("no check was made", done.stderr)


if __name__ == "__main__":
    unittest.main()
