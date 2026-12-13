# Your task: bring the public page of Haskoin up to date with a release

A new version of haskoin-store has just been released. The public service at
`https://api.haskoin.com/` has one page that presents Haskoin to a newcomer.
Bring that page up to date with the release, and change nothing else.

You have file tools only, in this folder:

- `index.html`: the page as it is published now. Edit this file in place.
- `README.md`: the README of the released version. It is the reference for
  every statement about what the software does and how it is installed. It
  is long: search it, and read the sections you need.
- `installing.md`: `docs/installing.md` of the released version: how the
  one install command works, its options, and the other ways to install.
- `CHANGELOG.md`: what changed in the release, under its version.
- `facts.md`: what the release script found out a minute ago: the version,
  where it is published, and what each public server answers.

When you are done, write `changes.md` (see the end).

## What to change

Read the whole page first, then check each of its statements against the
four sources.

- Correct what the release made untrue: a feature that is gone, a way to
  install or to run that changed, a requirement or a figure that changed, a
  note about a version being unreleased once it is released.
- Add what a newcomer now needs and the page lacks, in the section where it
  belongs. The usual case is in "Run your own": the page gives the one
  install command of the README's "Installing", exactly as the README
  writes it, as one line of code, says in a sentence what it does by
  default, and links to `docs/installing.md` on GitHub for its options and
  the other ways. It does not repeat the steps of `installing.md`.
- Remove what describes something the software no longer does.
- If the page is already right, change nothing. That is a good outcome.

## What to leave alone

- The design. Leave every `<style>` and `<script>` block exactly as it is,
  byte for byte, and reuse the classes that the page already has. A check
  that runs after you refuses a page whose style or script changed, that
  loads anything from another address, or that lost a section.
- The structure: the sections, their order, their `id`s and the navigation.
- The length and the voice. The page is short, and stays about as short. A
  sentence added usually replaces one.
- The maintainer's own statements, unless a source contradicts them: the
  contact details, who uses Haskoin in production, the notice that the
  public server is also a test bench, the licence.
- The comparison with other software: the section with the `id` `compare`
  ("Haskoin and other indexers") and the one sentence near the top of the
  page that links to it (the one whose link points to that `id`). Its
  statements about other projects come from a survey that your sources do
  not hold, and each carries a date: change no word of either. If a source shows
  that something there is no longer true of Haskoin itself, do not
  correct it: name it under "Not changed:" in `changes.md`.
- Other projects, anywhere on the page: add nothing about what another
  indexer or node does better than Haskoin, and no link to one.
- The title of the page and its address.

## Rules for the text

- Every statement must be supported by `README.md`, `installing.md`,
  `CHANGELOG.md` or `facts.md`. Never write from memory about Haskoin, Bitcoin Core or any
  other software, and never guess a figure. What you cannot support, leave
  out.
- State which version the public servers run only as `facts.md` reports it.
- Write as the page does: plain British English ("licence"), short factual
  sentences that each start with a capital letter, no praise of the
  software. Say how things are now: no "new in this version", no history.
- The project is written "Haskoin"; lowercase only in technical names such
  as `haskoin-store`. The page names no company, apart from the one line
  about who uses Haskoin in production, which stays as it is.
- The page sells nothing and offers nothing: no support, hosting, consulting,
  licences or prices, and nothing about the maintainer beyond the contact
  section as it stands.
- Haskoin Store is not a full node. It follows a Bitcoin Core or a Bitcoin
  Cash Node, which validates and talks to the network. Never write that the
  store validates, is a node, or connects to peers.
- No performance figure, count of users or claim that the sources do not
  make.
- The page must still read on a phone held upright: no wide table, no long
  unbroken line of code beyond what the page has.
- Link only to the pages the page already links to, to the README or the
  documents of the repository on GitHub, and to the pages of haskoin-store
  and haskoin-core on Hackage, as `facts.md` gives them. Every link is
  fetched by the check, which refuses the page if one does not answer: write
  none that you did not find in a source. `packages.haskoin.com` holds
  repositories for package managers and no page to read: name it as code,
  not as a link.
- Keep the `meta` descriptions of the page true to its text.

## `changes.md`

Write it last, in this form:

- First line: a summary of at most 70 characters, such as "The ways to
  install; version 3 is released". If you changed nothing: "Nothing to
  change".
- Then an empty line, and one line for each change: what the page said, what
  it says now, and the source that supports it (the file and its section).
- Then, under a line "Not changed:", anything you found doubtful and left
  for the maintainer, each with its reason. Leave the line out if there is
  nothing.
