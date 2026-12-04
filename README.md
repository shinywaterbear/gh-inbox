# gh-inbox

Your open PRs, review requests, assignments and personal-repo work in one
native macOS window, inferred from the account the GitHub CLI is logged in as.
Nothing to configure.

## Prerequisites

- macOS 14 or later to run the app.
- Swift 6.2 or later to build it, which the Command Line Tools ship on a
  recent enough macOS (`xcode-select --install`). Check with
  `swift --version`. The core library alone builds and tests with Swift 6.0.
- To run the tests, Xcode or a toolchain from swift.org; the Command Line
  Tools aren't enough. See [Development](#development).
- The [GitHub CLI](https://cli.github.com), logged in: `gh auth status`. See
  [Authentication](#authentication) for the scopes it needs.

## Build and install

```bash
script/build                          # builds dist/GhInbox.app
cp -R dist/GhInbox.app /Applications/
open /Applications/GhInbox.app
```

Any folder works; `~/Applications` keeps it to your account and needs no admin
rights.

A copy built on your own Mac opens without Gatekeeper prompts. Launched from
Finder or the Dock, it finds `gh` through your login shell's PATH.

For a quick look without installing, `swift run` starts it from the checkout.

## Updating

gh-inbox checks main hourly and shows a banner when it's behind. Click it to
update, rebuild and reopen:

- **Clone or fork:** main fast-forwards to this repository's main. If yours
  has commits of its own, it's left alone and the banner says how to merge.
- **Downloaded zip:** the latest zip unpacks into a new folder beside yours
  (`gh-inbox-13`) and builds there. An app you copied elsewhere is replaced;
  one still in the old folder's `dist` stays put and the new one opens. Once
  it opens, the old folder can go.

By hand: `git pull` (or download the zip again), `script/build`, copy
`dist/GhInbox.app` over your installed copy, and reopen.

The check fetches one small file from `raw.githubusercontent.com`, without
your token.

## Using it

- The sidebar lists six queues: what's asked of you (PRs whose author
  pushed since you reviewed them without approving, then review requests
  asked of you by name), those that came through your teams, your open
  PRs, what's assigned to you, what's left in repos you own, and broken
  builds. An item shows once, in the first queue that has it. `cmd-1` to
  `cmd-6` pick a queue; Tab, or the left and right arrows, move between
  the sidebar and the list.
- Broken builds watches every repository one of your teams can write to
  whose CODEOWNERS gives that team the whole repository: its last `*` rule
  names `@org/team`. It lists a workflow whose newest run on the default
  branch failed, a Dependabot PR that is stuck (a merge conflict, failing
  checks, or open 14 days or more), and an open Dependabot alert no PR is
  fixing, such as one whose security update failed. The repository list
  is looked up once a day.
- A long queue ends in "Load 25 more" and "Open on GitHub"; `cmd-l` and
  `shift-cmd-o` do the same from the keyboard.
- Your open PRs are grouped: approved, changes requested, awaiting review,
  then drafts.
- Click a row to open it in the browser, or select it with the arrow keys
  and press Return; `cmd-c` copies its link. Right-click a row to copy its
  link or `owner/repo#123` without opening it. `cmd-r` refreshes.
  It also refreshes on its own every 2 minutes while focused, every 10 in the
  background.
- Closing the window keeps gh-inbox in the Dock without fetching anything;
  click the Dock icon or press `cmd-0` to bring it back, `cmd-q` to quit.
- The All/Personal/Org tabs appear once both kinds of repository show up;
  `opt-cmd-1`/`2`/`3` pick one.

## JSON output

With `--json`, the same binary prints its queues to stdout and exits. It
never starts the app: no window, no Dock icon, and a running window is
unaffected. Run it from the installed app, or from a checkout without
installing:

```bash
/Applications/GhInbox.app/Contents/MacOS/gh-inbox --json
swift run -q gh-inbox --json --queue asked-of-me --limit 50
swift run -q gh-inbox --help    # every queue's key and what it holds
```

Only the JSON goes to stdout, so it pipes cleanly. It runs one refresh,
check states included. Updating the app updates it
too, so a symlink to the installed path on your PATH keeps working.

`queues` lists the window's queues. Each has its `key` and `name`, its
`items`, how many GitHub `matched`, whether a list is `truncated`, and an
`error` and `warnings` when something didn't load. Its `searches` hold each
GitHub search behind it: one for most queues, two for `asked-of-me`, whose
`part` is `pushed-since-your-review` or `requested` (null in a queue of
one search), each with its own `loaded`, `error`, `matched`, `truncated`,
why fewer show (`shortfall`) and `search_url`.
An item shows once, in the first queue that has it, as in the window; with
`--queue`, the earlier queues are still fetched to decide that, and one
that fails is named in the queue's `warnings` and exits 1. Each item has
its `url`, `repository`, `number`, `title`, `author`, `type`
(`pull_request`, `issue`, or in `broken-builds` `workflow_run` or
`security_alert`), `status` (the pill the window shows, such as `Merge
conflict` or `Update failed`, or null), `in_queues` (every queue it matched, the one it
shows in first), `parts` in `asked-of-me` (every part whose search returned
it, the one it shows under first: a PR pushed since your review that's also
re-requested of you reads `pushed-since-your-review`, `requested`), `draft`, `review` (`approved`,
`changes_requested`, `review_required` or null), `checks` (`passing`,
`failing`, `pending`, `none`, `unknown`, or null for an issue or alert), `route`
(how a review reached you, when known) and `updated_at`.
`refused_organizations` names each organization whose IP allow list
blocked this network; their items are missing, every queue's `warnings`
says so, and the run exits 1.

It exits 1 when any queue failed to load (the JSON still holds the rest and
each failure's reason) and 2 for a usage error.

While the window is open, each refresh that finishes also writes the same
JSON, every queue whichever tab is showing, to
`~/Library/Caches/gh-inbox/inbox.json`, with `generated_at` for when that
refresh finished. Reading it costs no requests; it's as fresh as the
window's own refreshes (every 2 minutes focused, 10 in the background, none
while closed), so check `generated_at` and run `--json` when it's too old:

```bash
jq '.queues[] | select(.key == "asked-of-me") | .items[].url' ~/Library/Caches/gh-inbox/inbox.json
```

## Development

`script/check` lints, builds and tests everything, the AppKit window
included. The tests need Swift Testing, and the Command Line Tools' Swift
can't load it: with only those, `script/check` stops at
`no such module 'Testing'`. You need one of the two setups below.

**If you have Xcode** (check with `ls -d /Applications/Xcode.app`), you need
nothing else. Open Xcode once and let it finish installing its components,
then in Terminal, from the checkout:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift format --in-place --recursive Package.swift Sources Tests
script/check
```

The `export` lasts only for that Terminal window; run it again in a new one.

**If you don't have Xcode**, install swiftly, swift.org's toolchain
installer, by following [swift.org/install/macos](https://www.swift.org/install/macos/).
Then, from the checkout:

```bash
swiftly install    # installs the version named in .swift-version
swift --version    # should name that version
swift format --in-place --recursive Package.swift Sources Tests
script/check
```

If `swift --version` still names an older Swift, open a new Terminal window
so swiftly's PATH change takes effect.

Changes are checked with the toolchain named in `.swift-version`. Xcode's
`swift format` can format a few things differently; where they disagree,
that version's formatting is the one that counts.

The app's behavior lives in `Sources/GhInboxCore`, which has no AppKit and
builds and tests on Linux too; `Sources/GhInboxUI` is the AppKit window around
it and `Sources/GhInbox` the app that opens it. See [CONTRIBUTING.md](CONTRIBUTING.md) before sending a change.

## Authentication

gh-inbox uses GitHub CLI's active credentials: each refresh asks
`gh auth token` for the token, then talks to GitHub's GraphQL API directly.
`GH_HOST` picks the host, as it does for `gh`. Standard `gh auth login`
covers its needs. For classic PATs and OAuth tokens, private repositories need `repo`
and organization/team access needs `read:org`. Check with `gh auth status`; for
stored CLI credentials, add missing scopes with
`gh auth refresh -s repo,read:org`. Organization SSO may require separate token
authorization.

`GH_TOKEN` or `GITHUB_TOKEN` overrides stored credentials and must be updated
separately. Fine-grained tokens use repository access and permissions instead
of these scopes; Broken builds also needs "Dependabot alerts: read" to list
alerts. Limited tokens may omit repositories from search results
without an error. See GitHub's [scope reference](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/scopes-for-oauth-apps)
and [CLI authentication guide](https://cli.github.com/manual/gh_auth_login).

Unlike `gh`, gh-inbox's requests use the macOS network settings: they go
through the system proxy, not `HTTPS_PROXY` or `NO_PROXY`, and trust the
certificates in your keychain, not `SSL_CERT_FILE`.

An organization with an IP allow list hides its items from search, without
an error, when you're off its network. So each refresh also asks GitHub's
REST API for your organizations and makes one small request into each;
one its allow list refuses gets a banner above every queue saying to
connect to its VPN.
