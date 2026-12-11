# Releases, migrations and documentation rules: details

Moved from CLAUDE.md. Read it before a release, a change of the database layout, or when you write documentation, long lines or scripts.

## The nodes at a release

"Always pin the latest node version whenever we release haskoin-store."
(the owner, 2026-12-07). In practice, before a release:

- Find the newest stable release of Bitcoin Core and of Bitcoin Cash Node
  from the projects' own sites (`bitcoincore.org`, `bitcoincashnode.org`
  with its GitLab and its `announcements` repository). No release
  candidate, no test build.
- If one is newer than its pin in the flake, pin it there, and publish
  its test image, as `docs/containers.md` says ("Upgrading the pinned
  node"), and move every other place that names the version with it
  (README, docs, the helpers of the tests, `docs/installing.md` with the
  SHA-256 of the archive it downloads, `fleet-package.sh`, CHANGELOG).
- Run the whole suite against the new nodes before the release.

## Database migrations

"In future versions of Store 3 I want migrations to be implemented. It's
just that no migration should happen from version 2 databases." (the
owner, 2026-12-08). In practice:

- A release after 3.0.0 that changes the layout of the database
  (`currentVersion` of `Haskoin.Store.Database.Version`) comes with a
  migration from the databases of the earlier releases of Store 3, with its
  tests and its documentation, so that a store that is updated keeps its
  database.
- No migration from a database of Store 2, nor from any layout older than
  that of 3.0.0, ever: such a database is built again from the node's
  files.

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
- The API reference (`/swagger.yaml`, `/openapi.json`) is generated from the
  endpoint definitions of haskoin-core (`Haskoin.Store.Api`). Update them
  there whenever an endpoint, a parameter, a response field or an error
  changes.
- The configuration tables in `README.md`: keep them in step with the options
  and environment variables in `app/Main.hs`.
- Haddock in `src` and `app`.

The data types, their encodings, the endpoint definitions and the API client
are in haskoin-core (`Haskoin.Store.*`), another repository. A change to them
is made there, pushed, and then picked up here by the pin of `stack.yaml`.
- Module headers and declaration comments: add Haddock for every new
  declaration, and fix comments that the change made wrong.

If a change needs no documentation update, say so explicitly when you report
the change, with the reason.

## How to write documentation here

Documentation explains the purpose and spirit of the code, not only its
behaviour. For every module and every significant type or function, say what
problem it solves and why it is designed the way it is, including the trade-offs
and the alternatives it rejects. A reader should come away knowing when to use
it and when not to. Keep to the structure the README already has, and put new
material in the section where a reader would look for it.

Write it so that it can be read at speaking speed by someone who has not
read the code. The documents of `docs/` were once accurate and hard to
follow, for their author too. `docs/tip-first.md` (in the history, until
2026-12-07) is the model:

- Start with the problem, in everyday words, before any name of the code.
  A page of `docs/` opens with "In short" and "Words used here".
- Define every word of the project where it is first used, and use it for
  one thing only: "the tip", "a decision", "the floor". The words that
  the pages share are in `docs/README.md`.
- Short sentences, one idea each, the subject first. What happens in
  order is a numbered list, and a comparison a small table.
- Say what is and why. How it was found belongs in the commit, unless it
  is the reason.
- Say how a claim is known with the five words of `docs/README.md`: by
  construction, proved, checked, sampled, tested.
- A new page is added to the table of `docs/README.md`.

## Line length

Every line of code must be shorter than 120 columns. This covers Haskell
source, tests, `package.yaml` and cabal files, CI workflows, scripts, and the
code examples in the documentation. Break long expressions, type signatures
and import lists over several lines rather than letting them run on.

- **Long strings:** split them over several lines in the least cluttered way
  that works. Pick the form that leaves the fewest quotes, backslashes and
  operators on the page:
  - `unwords [...]` or `unlines [...]` for messages and prose, one piece per
    line;
  - string gaps for text that has to stay a single literal, with a backslash
    at the end of one line and another at the start of the next:

    ```haskell
    msg =
      "The first part of a long message, \
      \and the rest of it."
    ```

  - `<>` only when neither of those reads better.
- **Long constants:** split them too, even when they have no natural break,
  such as hexadecimal test vectors, keys, hashes and base64 data. Cut them into
  pieces of equal width so that they line up, and join them with string gaps
  or `mconcat`.
- **Exceptions:** sometimes a line cannot be split because of a limitation of
  the language or of a tool, for example a generated file such as
  `stack.yaml.lock`, a URL or other value that a tool reads only on one line,
  or a format with no way to continue a line. Leave such lines long, but keep
  them rare, and add a comment explaining why where the format allows one.

## Embedded scripts

Put multi-line scripts in their own files whenever possible, rather than
embedding them in other files: for example, move a long `run:` block of a
GitHub Actions workflow into a script under `scripts/` and call it from the
workflow. A script in its own file can be read, linted and run on its own.

When a script has to stay embedded, lay it out to be read: one command per
line, indentation that shows its structure, a comment for any step that is not
obvious, and no long chains of commands joined with `&&` or `;` on one line.

## Checks

Build the documentation with `haskell-dev docs` and make sure it has no
warnings about broken markup. The command ends with a check of the comments:
a change must add nothing to what that check reports. It has nothing to
fix but three types that exported signatures name and their modules do
not export (`Limit` and `DeriveAddr` of `Haskoin.Store.Common`,
`DerivedCache` of `Haskoin.Store.Database.Reader`). What it reports
wrongly is in `known-doc-problems.txt`, each with why; a real problem is
fixed in the comment, never added there. CI builds the documentation
too, with `stack haddock`, on Ubuntu 26.04 with its packaged libraries.

List the lines of 120 columns or more with
`git ls-files '*.hs' '*.yaml' '*.cabal' '*.md' | xargs grep -n '.\{120,\}'`,
and fix every one that is code and is not one of the exceptions above.
