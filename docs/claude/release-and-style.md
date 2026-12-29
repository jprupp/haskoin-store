# Releases, migrations and documentation: details

Read this before a release, a change of the database layout, or when you write
documentation.

## The nodes at a release

"Always pin the latest node version whenever we release haskoin-store."
(the owner, 2026-12-07). In practice, before a release:

- Find the newest stable release of Bitcoin Core and of Bitcoin Cash Node
  from the projects' own sites (`bitcoincore.org`, `bitcoincashnode.org`
  with its GitLab and its `announcements` repository). No release
  candidate, no test build.
- If one is newer than its pin, move it in the flake of jprupp/haskoin
  (`nix/nodes/`, where `scripts/check-nix-pins` compares it) and in the places
  that pin the images, and move every other place that names the version with
  it (README, docs, the helpers of the tests, CHANGELOG).
- Run the whole suite against the new nodes before the release.

## Database migrations

"We may need those years from now. Since it takes only 22 minutes to
initialise, or perhaps a little more on groot, we don't need migrations
anymore." (the owner, 2026-12-26; it replaces his rule of 2026-12-08, which
asked for them after 3.0.0.) In practice:

- A change of the layout of the database (`storeVersion` of
  `Haskoin.Store.Database.Schema`) raises the version and says so in the
  CHANGELOG. It comes with no migration.
- A database of another version is refused, or with `--replace-old-database`
  built again from the node's files
  ([block-files.md](../block-files.md#a-database-of-another-version)).
- If first builds become slow again, ask the owner whether migrations are
  needed.

## Keep the documentation up to date with every change

Every change to this repository must update all the documentation it affects,
in the same commit or pull request. A change is not finished until its
documentation is. Before you finish, check each of these and update what the
change touches:

- `README.md`: features, installation steps, examples, configuration,
  tutorials, module overview and caveats. Code examples must still compile
  against the new code, and version numbers in examples must name the current
  release.
- `CHANGELOG.md`: describe the change under the next version.
- The API reference (`/openapi.json`) is generated from the
  endpoint definitions of haskoin-client (`Haskoin.Store.Api`). Update them
  there whenever an endpoint, a parameter, a response field or an error
  changes.
- The configuration tables in `README.md`: keep them in step with the options
  and environment variables in `app/Main.hs`.
- Haddock in `src` and `app`: add it for every new declaration, and fix
  comments that the change made wrong.

The data types, their encodings, the endpoint definitions and the API client
are in haskoin-client (`Haskoin.Store.*`), another repository. A change to them
is made there and merged first; the submodules of jprupp/haskoin bring it here.

If a change needs no documentation update, say so explicitly when you report
the change, with the reason.

## How to write documentation here

Documentation explains the purpose of the code, not only its
behaviour. For every module and every
significant type or function, say what problem it solves and why it is
designed the way it is. A
reader should come away knowing when to use it and when not to. Keep to the
structure the README already has, and put new material in the section where
a reader would look for it.

Write it so that someone who has not read the code can read it at speaking
speed. The rules:

- Start with the problem, in everyday words, before any name of the code.
  A page of `docs/` opens with "In short" and "Words used here".
- Define every word of the project where it is first used, and use it for
  one thing only: "the tip", "a decision", "the floor". The words that
  the pages share are in `docs/README.md`.
- Short sentences, one idea each, the subject first. What happens in
  order is a numbered list, and a comparison a small table.
- Say what is and why.
- Say how a claim is known with the four words of `docs/README.md`: by
  construction, checked, sampled, tested.
- A new page is added to the table of `docs/README.md`.

## Checks

Build the documentation with `haskell-dev docs` and make sure it has no
warnings about broken markup. The command ends with a check of the comments:
a change must add nothing to what that check reports. A real problem is
fixed in the comment.
