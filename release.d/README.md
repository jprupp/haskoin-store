# Release hooks

`haskell-release` runs the scripts in these folders. A hook gets
`RELEASE_VERSION`, `RELEASE_COMMIT`, `RELEASE_TAG` and `RELEASE_WORK` (a
folder kept for the commit), has no terminal, and leaves the working tree as
it was. A hook that ends well is marked done and skipped when the release is
run again; one that fails stops the release, and running it again goes on
from that hook (`--again` forgets the marks and keeps the work folder).

| Hook | When | What |
|---|---|---|
| `before-tag/50-nix-cache` | before the tag | checks that the Nix binary cache serves the commit; publishes nothing |
| `before-tag/60-packages` | before the tag, and on `--dry-run` | builds the `.deb` and `.rpm` files into `$RELEASE_WORK/packages`, signs the `.rpm` files, runs the fast tests, and checks that publishing can work; publishes nothing |
| `after-upload/60-packages` | after Hackage has the release | `packaging/publish --channel release` on `$RELEASE_WORK/packages`; builds nothing, so the files published are the files tested |

## Settings for the package hooks

`~/.config/haskoin-store/release.env`, on this computer only (it names the
key's path and the server's address). One `NAME=value` per line; the file is
read, not run.

| Setting | Meaning |
|---|---|
| `PACKAGES` | `on` or `off`. `off`: both hooks say "packages are off" and end well, a release without packages chosen in the open |
| `PACKAGES_REPO_KEY` | the path of the secret signing key (an unprotected export) |
| `PACKAGES_SITE` | the site folder on this computer, a copy of what the server holds |
| `PACKAGES_PUBLISH` | where rsync sends, as `packaging/publish --to` takes it |
| `PACKAGES_URL` | the public address, read back after a publish |

A missing file or setting stops the hook and says which. There are no
defaults. The upload key and ssh options are the defaults of
`packaging/publish`.

## When a hook stops

- **Before the tag:** nothing is public. Fix what the message names and run
  the release again; the packages already built are kept in
  `$RELEASE_WORK/packages` unless the commit changed.
- **After the upload:** the tag and Hackage stay. Run the release again: the
  hook before the tag is skipped, this one runs again, and
  `packaging/publish` sends only what the server lacks. If the message says
  the server does not serve the files as sent, everything is sent: wait for
  the server and run the same command again.

To run a hook by hand, set the four `RELEASE_` variables and run the file
from any folder. `packaging/check packages-hooks` tests both hooks.
