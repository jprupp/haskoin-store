# Releases, migrations and documentation: details

Read this before a release, a change of the database layout, or when you write
documentation.

## The nodes at a release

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

- A change of the layout of the database (`storeVersion` of
  `Haskoin.Store.Database.Schema`) raises the version and says so in the
  CHANGELOG. It comes with no migration.
- A database of another version is refused, or with `--replace-old-database`
  built again from the node's files
  ([block-files.md](../block-files.md#a-database-of-another-version)).
- If first builds become slow again, ask the owner whether migrations are
  needed.

## Changes across files

- Keep the common options in `README.md` and the full tables in `docs/configuration.md` in step with
  the options and environment variables in `app/Main.hs`.
- The data types, encodings, endpoint definitions and API client live in haskoin-client
  (`Haskoin.Store.*`). Change `Haskoin.Store.Api` for any change to the generated `/openapi.json`,
  including errors. Test the packages together and merge the client first.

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
