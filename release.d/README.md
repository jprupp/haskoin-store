# The hooks of a release

A release of haskoin-store is more than an upload to Hackage. This folder
holds what else a release does, as hooks that
[`haskell-release`](https://github.com/jprupp/tools#haskell-release) runs by
itself, so that the maintainer starts one command and types one password:

- `before-tag/*` run once the archives are built and before the tag exists.
  They publish nothing: a failure there stops a release that nobody has seen.
  `haskell-release --dry-run` runs them too.
- `after-upload/*` run once Hackage has the package and its documentation.
  They publish the rest. One that fails stops the script; the same command
  goes on from it, since a hook that ended well is not run twice for one
  commit.

Every file of those two folders is a hook, run in the order of its name; what
a hook needs beside itself (a longer script, an agent's instructions) is in a
folder of its own here. `haskell-release` gives a hook the release in
`RELEASE_NAME`, `RELEASE_VERSION`, `RELEASE_TAG`, `RELEASE_COMMIT`,
`RELEASE_SDIST` and `RELEASE_WORK`, a folder that lasts for that commit.

All the hooks, in the order in which they run:

| Hook | What it does | How long |
| --- | --- | --- |
| `before-tag/10-packages-ready` | Sees that every step below can run: settings, keys, tools, the server | seconds |
| `before-tag/12-bases-current` | Sees that the three bases of the Stack tests are the latest Fedora, Ubuntu LTS and regular Ubuntu: the release stops while a line of `suite-bases` is behind, and with no network | seconds |
| `before-tag/15-pod-images` | Sees that the images of the pods, published before the release, are this commit's and served to anyone | seconds |
| `before-tag/20-website-ready` | Sees that the page of the service can be brought up to date later | seconds |
| `before-tag/30-packages-build` | The images of the pods pulled, the pod packages, the Nix cache, the stamped `install.sh` | under an hour, less when warm |
| `before-tag/40-release-tests` | The deep tests, `scripts/release-tests`, on the packages just built, among them the whole suite with Stack in the VMs of Fedora and of two Ubuntus (`suite-vm`): all must pass before the release goes ahead | hours |
| `after-upload/05-pod-images` | The images of the pods tagged with the release's version | seconds |
| `after-upload/10-packages-sign` | The signed repositories, with `install.sh` and its signature | a minute or two |
| `after-upload/20-packages-upload` | The repositories and the Nix cache uploaded, then checked from the outside | minutes |
| `after-upload/30-install-script` | `install.sh` and `install.sh.asc`, last, then checked | seconds |
| `after-upload/50-website` | The page of the service brought up to date | minutes |

The tests come after the builds, so that the packages they install are
the files that will be published; the page comes after the packages, so
that what it says of them is true when it is written.

## The images of the pods

The installer pulls the image of each pod from ghcr.io by the digest that
`containers/pod/images` names, and the pod packages hold the same images.
haskell-release tags the commit it starts from, and no hook may make a
commit, so the images are published and the table committed before it
starts:

```sh
scripts/publish-images pod        # builds the six images, pushes them, writes the table
git commit -m "Pod images of 3.0.0" containers/pod/images
git push
haskell-release
```

`publish-images pod` pushes each image under a candidate's tag,
`VERSION-COMMIT`; nothing names the images yet but the table on master.
`15-pod-images` checks that the table is of the release and of this
commit, nothing but the table changed since the commit that the images
were built from, and that anyone can pull each image with its content ID
(a new package on ghcr.io is private until the owner makes it public in
the browser). `30-packages-build` pulls them into the pod packages, and
the deep tests install them. Only then does `05-pod-images` tag them with
the version; the digests, and so the table, stay. A release whose tests
fail leaves candidates that nothing installs: fix, commit, and publish
again.

## Settings

The hooks publish to the maintainer's own machines, whose addresses are not
the repository's business. They read them from a file of lines `NAME=value`,
`~/.config/haskoin-store/release.env` (or the file that
`HASKOIN_RELEASE_SETTINGS` names). A hook stops when a setting it needs is
missing: nothing has a silent default that would publish to the wrong place,
or skip a step unnoticed. Who releases without one of the steps says so, as
`WEBSITE=off`.

| Setting | What it is |
| --- | --- |
| `WEBSITE` | `on`, or `off` to leave the page alone |
| `WEBSITE_REPOSITORY` | The git repository that holds the page, as `git clone` takes it |
| `WEBSITE_FILE` | The path of the page in that repository |
| `WEBSITE_PUBLISH` | The rsync address of the file that the service serves |
| `WEBSITE_BACKUPS` | The rsync address of the folder that keeps the old pages |
| `WEBSITE_URL` | The page's address (default `https://api.haskoin.com/`) |
| `WEBSITE_NETWORKS` | The networks whose servers the facts name (default: all four) |
| `WEBSITE_MODEL` | The model of the agent, as `claude --model` takes it (default `opus`) |
| `TESTS` | The deep tests: `all` (the default: those of `scripts/release-tests all --list`, each alone), `off`, or tests of `scripts/release-tests` with their arguments, separated by commas (`pins,host-vm ubuntu`) |
| `PACKAGES` | `on`, or `off` to build and publish no package |
| `PACKAGES_PUBLISH` | The rsync address of the top folder of `https://packages.haskoin.com/`, as `user@host:/path/` |
| `PACKAGES_NIX_PUBLISH` | The rsync address of the folder of the Nix cache, `https://packages.haskoin.com/nix` |
| `PACKAGES_URL` | The address the repositories are read back from (default `https://packages.haskoin.com`) |
| `PACKAGES_SITE` | The local folder of the repositories, the same at every release: it holds every package published so far |
| `PACKAGES_REPO_KEY` | The armored secret key of the APT and DNF repositories, with no passphrase |
| `PACKAGES_NIX_KEY` | The secret key of the Nix cache, as `nix key generate-secret` writes it |

A name that starts with `PACKAGES_`, `TESTS_` or `WEBSITE_` and is not in
this table stops the hooks that read it: a misspelt setting is not taken
for a missing one.

## The packages and the deep tests

Everything that a maintainer would otherwise type at a release (the by-hand
steps of `docs/packaging.md` and `docs/containers.md`) is done by plain
scripts of `packages/`, one for each hook, whose headers say the steps:

1. **`ready`** runs the `--check` of `build`, `tests`, `sign`, `upload` and
   `install-script`, and reports every
   one that fails with what to set: in seconds, before the hours of
   builds and tests.
   It compares the public half of each secret key with the key that the
   repository publishes (`packaging/haskoin-store.asc`, and the key of
   `containers/pod/nix-cache`), without printing or copying the secret;
   sees that the key of the repositories signs, with no passphrase, in a
   container whose files are all in memory (`packaging/repo
   --check-key`); that rsync lists both folders of the server; and that
   `PACKAGES_SITE` holds every package file that the server holds, since
   the indexes are written again from that folder and would forget a
   package it lacks.
2. **`bases`** (the hook `12-bases-current`, seconds) runs
   `scripts/check-bases`, which asks Ubuntu (`changelogs.ubuntu.com/meta-release`:
   the newest LTS and the newest regular release whose date has passed) and
   Fedora (`fedoraproject.org/releases.json`: the newest stable release,
   neither a beta nor rawhide), and stops the release when a line of
   `scripts/release-tests.d/suite-bases` is behind. It says which line to
   change and to what, and when the new release has no cloud image yet,
   that it has none. With no network it fails, never passes. A release
   with `TESTS=off` skips it.

   **Moving to a new release** (Ubuntu's in April and October, Fedora's in
   spring and autumn): change the line as the message says (version, URL of
   the image, URL of its checksums), run `scripts/release-tests suite-vm
   fedora` (or `ubuntu`, `ubuntu-latest`) once on the new line, and
   release. When a new LTS comes, `ubuntu-lts` takes it and
   `ubuntu-latest` the regular release after it. The other tests that
   name these machines (`host-vm`, `pod-user`, `pod-system`) follow the
   table too.
3. **`build`** pulls the images of the pods (`scripts/publish-images pod-check --out`),
   builds the pod packages (`packaging/build --release VERSION`), writes the
   Nix cache of what the release adds (`scripts/publish-nix-cache`, no
   upload), and stamps `install.sh` (`containers/pod/setup --stamp`), all
   into the release's work folder. Before the tag, `packaging/version`
   gives a pre-release (`3.0.0~DATE.COMMIT`); `--release` makes the
   packages carry the plain version of the release, and refuses one that
   is not `package.yaml`'s, or whose tag names another commit.
4. **`tests`** runs the tests of `scripts/release-tests all`, which
   `release-tests all --list` names, or the tests that `TESTS` names, each
   alone, as `release-tests --release VERSION WORK TEST`: the pod package
   tests install the packages that `build` left in the work folder, the
   files to be published, and build none again (without packages,
   `PACKAGES=off`, they build their own, as by hand). Among them is the
   whole suite with Stack, `suite-vm`, on the three bases of `suite-bases`
   (the latest Fedora, Ubuntu LTS and regular Ubuntu), each in a VM of this
   machine: a release does not go ahead unless all three passed. Each that passes is
   noted for the commit, under
   `~/.local/state/haskoin-store/release-tests/`, whatever ran it: a
   second run on the same commit, even `haskell-release --again`, repeats
   only the tests that did not pass. Under `all`, one that fails does not
   stop the others; in a list of `TESTS`, it stops the rest.
5. **`sign`** runs `packaging/repo --install-script`: the release's
   packages join `PACKAGES_SITE`, the indexes are written again and
   signed, and `install.sh` gets its detached signature, `install.sh.asc`,
   by the same key, which is read only inside the containers.
6. **`upload`** sends with `rsync -a --chmod=D755,F644`, never
   `--delete`: the package files, then `dists/` and `repodata/`, then
   `keys/`; the Nix cache's `nar/`, then its `.narinfo` files, then
   `nix-cache-info`. Then it reads back from `PACKAGES_URL` each signed
   index, compares it with what was sent and checks its signature
   against `packaging/haskoin-store.asc`, asks for every package file of
   the release, and checks that each `.narinfo` of the release is served
   and signed under the name of the cache's key.
7. **`install-script`** sends `install.sh` and `install.sh.asc` last, as
   they name what the repositories serve. Only rsync may reach the
   server, so they go in one rsync with `--delay-updates`: rsync writes
   both aside on the server and renames them into place together at the
   end, one right after the other. A script and a signature of two
   releases meet only for that instant, and a user who checks then is
   refused, never misled. The files served are then compared and checked
   again.

A step that fails stops the release; the same command goes on from it.
Inside `build`, each step that ended well is noted in the work folder; the
uploads send only what the server lacks; and signing again writes the same
repositories. A hook that ended well is not run again (`haskell-release`).

What the server's administrator asked, and the scripts hold to: only
rsync over ssh, to the paths of the settings; files 644 and folders 755;
nothing deleted, the old repodata files of DNF included; packages before
indexes, the Nix archives before the `.narinfo` files before
`nix-cache-info`, and `install.sh` last.

After a change to these scripts, `packages/test` runs the hooks from end
to end in a copy of the repository: a folder stands in for the server,
reached with rsync and served over HTTP by the test, a throwaway key for
each secret key, and scripts of `packages/stand-ins/` for the hours of
tests and builds, with real packages of a few bytes. `packaging/repo`, its
containers and every signature are the real ones; a run takes some
minutes and needs Podman. It also tests `packaging/version --release`,
the order of the hooks, that each deep test is handed the release's work
folder and version, and the marks of the tests: under `all`, a second run
after a failure repeats only the test that failed. Of the real
`scripts/release-tests` it runs `all --list` and the check of
`--release` on the packages of a few bytes.
What only a real release shows: the real builds, the real server and its
cache, and the real keys.

## The page of the service

`before-tag/20-website-ready` and `after-upload/50-website` both run
`website/update`, whose header says the steps. The page at
<https://api.haskoin.com/> tells a newcomer what Haskoin does and how to run
their own. A release makes some of it untrue (a way to install, a
requirement, a note that a version is not out yet), and which sentences is
found by reading, not by a rule: the edit is an agent's, started with the
`claude` command, which must be on the `PATH` and signed in.

The design gives the agent the judgement and nothing else:

- **It has no power.** It runs with file tools only, confined to one folder,
  with no shell, no network, and none of the maintainer's instructions,
  connectors or settings. The script fetches what it needs to know
  beforehand (`website/facts`) and does every step that reaches a machine.
- **Its sources are the release's.** It gets the page, the released README,
  `docs/installing.md` and CHANGELOG, and the facts, and its instructions (`website/prompt.md`)
  let it state nothing else.
- **Its work is checked by plain code** (`website/check`): the style and the
  script of the page byte for byte, nothing loaded from elsewhere, every
  section still there, no new contact link, every link alive. A page that
  fails is not published, and the release stops for a person to look.
- **The repository stays the source.** The page is committed and pushed
  before it is published, from a fresh clone, and the hook refuses to start
  when the repository and the live page differ.

What it does not do: it does not upgrade the servers behind the page, and it
cannot tell a server built from the release from one built just before it.
It writes about the version that the servers run only what they report.

To read what the agent would write without publishing anything, at any time:

```sh
release.d/website/update --draft
```

It prints the agent's list of changes and where the new page and its
difference from the live one are.

After a change to these scripts, `release.d/website/test` runs the whole of
`update` against a repository, a web server and an agent of its own making:
the clone, the check, the commit, the push, the backup and the publication
are the real ones, and nothing real is touched.
