# `.bton/flow.json`, version 1

A repo's flow tells Bton whose move each open PR is and what Bton may start for it. Bton reads
the file from the repo's **default branch** on GitHub, never from a PR branch or a local
clone, so a PR cannot change the commands Bton runs. A missing file means "no flow": the repo's
PRs are shown and nothing is dispatched. An unknown `version` means "flow not supported", with
the same result.

Examples: [`examples/team.flow.json`](../examples/team.flow.json) (a three-tier review process
with a decision step) and [`examples/sandbox.flow.json`](../examples/sandbox.flow.json) (the e2e test's).

## Fields

| Field | Meaning |
|-------|---------|
| `version` | `1`. |
| `base` | The branch PRs must target. A PR with another base is shown and never dispatched. |
| `tier` | `{ "marker", "values", "default", "paths"?, "only"? }`: how a PR body names its tier, which changed files raise it, and which lower it when they are all the PR changes (below). |
| `reviews` | Per tier, the headings that count as a review: `[{ "heading", "notByAuthor"? }]`. |
| `fixed` | The heading of a response comment, e.g. `## Fixed:`. |
| `reviewers` | Optional logins for the reviewer rotation (below). |
| `moves` | Ordered list of `{ "move", "when": [predicate...], "who", "owner"? }`. First match wins. `owner` is `who` for Btons from 0.14.1 on, read instead of `who` when present (below). |
| `dispatch` | Per move name, what Bton starts for it (below). A move without an entry is a human's. |
| `checks` | `{ "beforeSession": [argv...], "beforeMerge": [argv...], "fresh": [argv...], "together": [[argv, argv...]...], "cache": { "key": ["bun.lock"], "paths": ["node_modules"] } }`. A dispatch rule's own `checks` list replaces the flow's for that move. Checks run one after another; `together` names groups of argv the team declares independent (each at least two, an argv in one group only), and consecutive checks of one group that have no receipt start at the same time, each with its own time limit and its output as one block in the job's log: lint and typecheck together take the longer of the two, not the sum. The first failure ends the others and is what the job reports. Independence is declared, never inferred: two checks that share a database, an output directory or all the CPU stay apart. A check that passed is not run again for the same code: after each passing check the job saves a receipt with the tree of the commit it ran on, the base tip, a fingerprint of the repo's environment and whether a person pressed, and any later job in the repo (another move on the same head, another PR whose head has the same tree) over the same base tip skips a check it finds a matching receipt for, logging "not run again" with that job's id. A check that fails leaves the ones before it covered. List under `fresh` the argv that must run every time (one that reads a service or the clock is not a function of the tree). A merge rule with `checks_green:<name>` lets `beforeMerge` drop the suite that CI already ran on the head (lexito: about 4 minutes per merge); a PR whose CI is still running has no due move until it is green, so put a human move after it (`{ "move": "ci", "when": ["approved_current_head"], "who": "author" }`) if the row should say so. The argv run in the worktree with the repo's environment from Settings > Repos, each stopped after the move's `timeoutMinutes`; their output reaches the job's log as it comes. When a person started the move (Merge, the move's pill, Retry, Run Next, Take it) rather than the sync, checks and the merge command also see `BTON_PRESSED=1`, so a check that guards a person's decision can let the press through: `["bash", "-c", "test -n \"${BTON_PRESSED:-}\" \|\| git diff --quiet origin/develop...HEAD -- migrations/"]`.`cache` is opt-in: before a PR job's checks run, each `paths` directory the worktree lacks is copied in from `~/.bton/cache/<repo>/<key>/` (an APFS clone), the key being a digest of the `key` files' bytes in the worktree; after every check passed, a directory the worktree has and the cache lacks is copied out. A new PR's first run then starts from the last install with the same lockfile. A copy that fails is noted on the job and never fails it; nothing is evicted, so the owner clears the directory (`rm -rf ~/.bton/cache/<repo>`). Worth it where an install takes minutes, not seconds: measured at 2 s on a bun repo, so the team example leaves it off. A check that passed is not run again for the same code: after each passing check the job saves a receipt with the tree of the commit it ran on, the base tip, a fingerprint of the repo's environment and whether a person pressed, and any later job in the repo (another move on the same head, another PR whose head has the same tree) over the same base tip skips a check it finds a matching receipt for, logging "not run again" with that job's id. A check that fails leaves the ones before it covered. List under `fresh` the argv that must run every time (one that reads a service or the clock is not a function of the tree). A merge rule with `checks_green:<name>` lets `beforeMerge` drop the suite that CI already ran on the head (lexito: about 4 minutes per merge); a PR whose CI is still running has no due move until it is green, so put a human move after it (`{ "move": "ci", "when": ["approved_current_head"], "who": "author" }`) if the row should say so. The argv run in the worktree with the repo's environment from Settings > Repos, each stopped after the move's `timeoutMinutes`; their output reaches the job's log as it comes. When a person started the move (Merge, the move's pill, Retry, Run Next, Take it) rather than the sync, checks and the merge command also see `BTON_PRESSED=1`, so a check that guards a person's decision can let the press through: `["bash", "-c", "test -n \"${BTON_PRESSED:-}\" \|\| git diff --quiet origin/develop...HEAD -- migrations/"]`. |
| `intake` | Optional: how an agent takes a `stage:ready` issue (below). |
| `caps` | `{ "openPullRequestsPerDeveloper", "openPullRequestsTeam" }`, checked before intake. |
| `stale` | `{ "pingHours", "escalateHours", "escalateTo" }`: a PR move that waits longer than `pingHours` gets one comment pinging its owner from the author's Bton, and past `escalateHours` one mentioning `escalateTo`; the clock is the head commit or the latest comment by a person. On the Mac that works the repo's issues ("Work the issues here" on the repo card), an open issue someone is assigned to gets the same from the issue author's Bton: its clock is the last assignment or label change, or the latest comment by a person (never Bton's own markers or the triager's line), so a ping is not its own answer and a new assignment, label or comment starts a new wait. A notice posted after the wait began is that wait's notice, whatever second each Mac reads the wait's start as, so a wait is pinged once on any Mac: under the issue's lease, before posting, Bton reads every comment of the issue again (the sync reads the last 20) and posts nothing when the notice is there or no longer due. An issue waiting on the owner (a mention, an open Decisions row) is the owner's wait, not the assignee's, and gets no ping. |
| `decision` | Optional `{ "heading", "move", "by" }`: a ruling that ends a review loop (below). |
| `decide` | Optional `{ "by", "agent"?, "prompt"?, "timeoutMinutes"?, "except"? }`: the Bton of a login in `by` decides, in their place, the questions put to them on issues (below). |
| `keepOpen` | Optional `{ "labels": [...] }`: an issue with one of these labels stays open when a PR naming it merges; the merge move turns the body's closing keyword before it into `Refs` first (below). |
| `release` | Optional `{ "from", "to", "who", "when", "blockedBy"?, "checks"?, "merge"?, "timeoutMinutes"? }`: how `from` (develop) is released to `to` (main). `when` is a list of predicates of which the first match makes a release due, with its reason on the page and in the footer (`ahead_commits:N` -> "N commits ahead", `ahead_days:N` -> "N days ahead", counted from the oldest commit `to` lacks, `features_waiting:N` -> "N features waiting", the registry's features in develop); `blockedBy` any match blocks it (`pr_in_review_on_paths:<glob>`: an open, non-draft PR into `from` touching the glob; `release_pr_open` is implied and only keeps a second release PR from opening, never the merge of the open one); `who` is the login whose Bton opens and merges it, everyone else sees the state; `checks` are argv run in a worktree at the release PR's head (the `from` tip) before the merge, each stopped at `timeoutMinutes` (40 by default), failing closed; `merge` is `merge-commit` (default: `gh pr merge <n> --merge --match-head-commit <head>`) or `fast-forward` (`git push origin <head>:refs/heads/<to>`, refused when `to` moved). When due (or on the owner's Release press on the repo's page, which skips `when` but not `blockedBy`), Bton opens the PR `from -> to` titled `Release <from> -> <to>: <n> features` with the release notes from the registry; the open PR merges on the press, or on its own when the repo starts its moves and the release is still due. The release PR gets no flow move. With a `release` section the repo page tells a feature "in develop" from one "live" on `to`. |

`who`, `dispatch.<move>.agent` and `dispatch.<move>.prompt` take either one value or an object
keyed by tier (`{ "quick fix": "author", "feature": "assignee" }`).

## Tier

The tier comes from the first line of the PR body that contains `tier.marker` (for example
`Tier:`, compared ignoring case). In the rest of that line, each of `tier.values` is looked for
as a whole word or phrase, ignoring case. If exactly one value appears, that is the tier;
otherwise (no such line, no value, or several) it is `tier.default`. So the PR template's
unedited `**Tier:** quick fix | feature | high-risk` gives the default.

Lines like these are all valid: `**Tier:** quick fix`, `Tier: quick fix.`,
`**Tier: quick fix.** No migration...`, `**Tier: High-risk** (migration, PII).`,
`**Tier:** feature. No migration, no runtime code...`.

### Tier floored by paths

The author names a tier, but the change sets a floor. `tier.paths` maps a tier to globs:

```json
"tier": { "marker": "Tier:", "values": ["quick fix", "feature", "high-risk"], "default": "feature",
          "paths": { "high-risk": ["migrations/**", ".github/**", "scripts/wt"], "feature": ["gateway/src/tools/**"] } }
```

A PR's tier is the highest of the one its body names (or `default`) and every `paths` tier that
one of its changed files matches, in the order of `values` (lowest first). The files come from
GitHub with the PR, never from the local tree; a PR with more than 3000 changed files (all GitHub lists) counts as the
highest tier. The PR row's tier chip says what raised it on hover (`high-risk: migrations/031_x.sql`)
and `bton moves` prints it. Globs follow gitignore syntax against the path from the repo root: `*`
and `?` stay inside one path part, `**` crosses parts, a pattern with a slash is anchored at the
root and one without matches at any depth, and a directory's pattern covers what is under it.
There is no negation or `[...]` class, and a `paths` key that is not one of `values`, or a pattern
starting with `!` or containing `[` or a backslash, makes the flow invalid. A PR whose file list
GitHub did not return counts as the highest tier. Without `paths` the body's tier stands.

### Tier lowered by only

`tier.only` maps a tier to globs the other way round: a PR is lowered to that tier when every
changed file matches one of them, the list is complete (not truncated, not empty) and the body
names no tier but the default (a template that pre-fills `Tier: feature` does not stop it). An
`only` tier is earned by the files, never claimed: `Tier: docs` on a PR that changes code counts
as naming nothing. Any other tier the author names stands, and `paths` raise the lowered tier
again, so `SECURITY.md` under a high-risk glob wins over `*.md` under `only`. Several `only` tiers
give the lowest one whose globs cover every file. The chip's hover reads
`docs: only 2 files, all under tier.only`. Keep the allowlist to files that cannot run
(`["*.md", "docs/**/*.md"]`): the lowering is by path, never by line count, and a markdown file
can carry an executable example, so give the tier a review that reads the files. With a
`dispatch.review.command` beside per-tier agents (below), the `docs` tier gets a command review
whose verdict is policy, not judgment:

```json
"tier": { "marker": "Tier:", "values": ["docs", "quick fix", "feature", "high-risk"], "default": "feature",
          "only": { "docs": ["*.md", "docs/**/*.md"] } },
"reviews": { "docs": [{ "heading": "## Review:" }], ... },
"dispatch": { "review": { "command": ["bton", "docs-review", "{number}", "{head}", "{base}", "{tier}"],
                          "agent": { "quick fix": "codex", "feature": "claude", "high-risk": "claude" }, ... } }
```

## Reviews

Only a comment's **first line** is read. It is a review when:

1. it starts with a heading listed for the PR's tier in `reviews`;
2. right after the heading (spaces allowed) comes the verdict word `approve`, `changes` or
   `blocked` (ignoring case). Words after the verdict are fine: `## Review: changes needed`,
   `## Review: approve with nits`;
3. somewhere after that it names a commit: `(head ` then 7 to 40 hex digits, optionally in
   backticks: `(head 1d7d8b35)`, `(head 1d7d8b35; high-risk: ...)`, ``(head `94836b2b`)``;
4. if the heading's entry has `"notByAuthor": true`, the comment's author is not the PR's author.

A heading without the verdict word or without a head is not a review and changes nothing.

A review **counts for** the current head by the commit it names (ignoring case):

- An `approve` counts only when it names the head by its whole id: all 40 digits of the PR's
  `headRefOid`. The start of an id is not enough. A commit whose id starts with eight chosen
  digits takes minutes to make, so whoever can push to the PR could push, after the approval, a
  commit that reads as the approved one. An approval that gives fewer digits is still the PR's
  latest review, and it counts for no commit: the head is then a head with no review.
- A `changes` or a `blocked` counts when the digits it gives are the start of the head's id.
  A rejection taken for the wrong commit holds the PR, sends it to its fix or its decision and
  counts as a round. It approves nothing, and whoever can push to a PR can bring a rejection on
  it anyway. So the start of an id can stop a PR and can never pass one.

Bton writes the whole id itself. When it posts a review (`"post": "comment"`), the first line
gets the id of the commit the reviewer was given wherever the reviewer wrote fewer digits. A
review typed by hand needs all 40 digits to approve. When the latest review approves the head,
or a commit under the head's merge commits, by fewer digits, the PR's row, the log and
`bton moves` say so
(`the approval of a6b54fa1 does not count: it names 8 of the 40 digits of the commit's id`).
The rule is each Mac's: a Mac on an older Bton still posts the reviewer's text as it is and
still takes the start of an id for the head, so the rule holds for a repo once every Mac that
merges there has it.

A **response** is a comment whose first line starts with `fixed`, or a push (the latest review
no longer counts for the current head).

Comments carrying Bton's marker `<!-- bton:` anywhere in the body are dropped before any of
this: Bton's own failure and staleness comments never change a move.

A **decision** is a comment from one of `decision.by` (with write access) whose first line is
`<decision.heading> approve|changes|blocked (head <sha>)`. It counts as a review in every tier,
also on a PR its writer authored (`notByAuthor` does not apply), so an approve on the current
head makes the move `merge` and a `changes` makes it `fix`. The id rule above holds for it too:
an approve needs the head's whole id, which Bton writes when it posts the decision and a
decision typed by hand must give. `changes_rounds_at_least` counts only
the reviews after the latest decision, so the round cap starts over. When the `decision.move`
move is dispatched with `"post": "comment"`, its agent's final message must start with the
decision heading, and once Bton posts it, it removes the labels that held that move (its
`label:` conditions no other rule names), so the PR moves on; if one can't be removed, the job
fails saying which. A `decision.heading` that overlaps a review heading makes the flow invalid.
Limit: a decision move runs once per head, so a second round cap on the same head (fixes and
reviews without a push) waits for the next push. The same limit meets a decision of your own
that approved by the start of an id: it counts for no commit, the review runs once more
("Dispatch"), and when that review is also your own and rejects, the decision does not run again
on that head: the PR waits for a push, or for a decision typed with the whole id. A teammate's
review opens a round, and the decision runs in it.

## Predicates

All predicates of a move's `when` must hold. An empty `when` always holds.

A `hold` label on a PR stops every move whose rule waits on `approved_current_head` (the merge):
the PR gets a `hold` move instead, owned by whoever the merge would go to, done by hand, and the
merge is due again once someone removes the label. The merge's last read of the PR, right before
its command, reads the labels too.

| Predicate | Holds when |
|-----------|------------|
| `label:<name>` | the PR has that label |
| `draft` | the PR is a draft |
| `conflicting` | GitHub reports the PR conflicts with its base. `UNKNOWN` (GitHub still working it out after a push) does not count |
| `no_review_or_response_newer` | no review counts yet, or the latest review counts neither for the current head ("Reviews" says when: an approval only by the whole id) nor for a commit whose review the head still carries (`approved_current_head` says which), or a `fixed` comment is newer than the latest review |
| `approved_current_head` | no reviewer's `changes` or `blocked` of the head stands (each reviewer's latest review is read: one that rejects the head, with no `fixed` and no approving decision after it, stands, so one reviewer's approve never overrules another's findings; the merge move reads the comments again right before its command and refuses with `reviews changed: ` when one stands, and a review agent's approve is not posted over one), and the latest review's verdict is `approve` and it names, by its whole id ("Reviews"), the current head or a commit the current head reaches through clean merges of the base alone, so a branch brought up to date with its base goes straight to the merge and not back to review. A merge commit is clean when Bton finds, in this Mac's clone of the repo, that it has exactly two parents, that its tree is the one `git merge-tree` makes of them, and that its second parent is in the PR's base branch as GitHub just gave its tip: what it holds is then what this Mac's git makes of the reviewed commit and the base, and whoever pushed it chose no line of it. Bton walks down from the head, one merge commit at a time, and stops at the first it does not find clean: a merge commit with more than two parents, a conflict resolved by hand, a merge commit changed after git made it, a merge of a commit that is not in the base, a check that could not be made (for example no clone chosen for the repo on this Mac, a commit the clone lacks and cannot fetch, git failing or not finishing in time), or the eleventh merge commit in a row. A review of a commit the walk reached still counts for the head, the commit it stopped at included: every merge commit above that commit is clean. A review of a commit under the one it stopped at does not count, and the head is then a head with no review (`no_review_or_response_newer`). When the latest review approves a commit that GitHub lists under the head's merge commits and that approval does not count, the PR's row, the log and `bton moves` say why, with the commit where the walk stopped when there is one (`the approval of a6b54fa does not carry to 1c2d3e4: 1c2d3e4 resolves a conflict by hand`). An approval that names such a commit by fewer than 40 digits has the note of "Reviews" and not this one. An approval that still counts leaves no note. Every read makes the check again, in the clone as it is then: nothing is kept from the read before, so a verdict changes when the clone does. To check, Bton fetches the commits the clone lacks by their id, which adds objects to the clone and nothing else: no ref, no `FETCH_HEAD`, no change to the working tree. The verdict is this Mac's: git takes the merge attributes from the working tree of the clone (the `.gitattributes` of whatever is checked out there) and the merge settings from the clone's and this Mac's git config, and they decide what a clean merge is. A merge driver defined in that config runs in the check as it runs in a merge, and what it writes is then what such a merge commit holds |
| `latest_review_changes_or_blocked` | the latest review's verdict is `changes` or `blocked`, or a rejection stands under a later approve (see `approved_current_head`) |
| `changes_rounds_at_least:<n>` | the latest review's verdict is `changes` or `blocked`, and at least `n` of the PR's counting reviews since the latest decision have a `changes` or `blocked` verdict |
| `checks_green:<name>[,<name>...]` | every named GitHub check (a check run's name, or a commit status's context) is green on the head commit: completed with the conclusion SUCCESS, or the status SUCCESS. Pending, failed, cancelled, skipped, neutral or absent is not green, nor is a head with more checks than Bton read (50). A PR that changes a file under `.github/workflows/` is gated like any other. Its checks ran the PR's own copy of the workflows (a check is matched by name, and a PR can change what a name runs or add a workflow with that name), as they ran the PR's own copy of every script a workflow calls, so the review is what vouches for a CI change, where one read that head: an approval carried over a merge commit (`approved_current_head`) did not. To make the flow's merge move wait for a reader other than the author on CI changes, put `.github/**` under a `tier.paths` tier whose reviews are `notByAuthor` (Tier floored by paths, above). That holds for a counting review only: a decision counts from the PR's author too, and the carried approval asks no reader. A re-run replaces the older run of the same name. Names are trimmed; an empty name makes the flow invalid. A command move whose rule has this predicate reads the checks again on the exact head right before the command and refuses (`checks not green: gate pending`) when any is not green or the read fails |

"Latest" is by comment creation time.

## Who

- `author`: the PR's author.
- `assignee`: the PR's first assignee (passing over the author on a review the tier never counts
  from them, below). With none, and `reviewers` set, the **rotation** picks
  one: `reviewers` without the PR author (ignoring case), indexed by the PR number modulo its
  length. Every Mac computes the same pick. The author's Bton assigns that login on GitHub, once
  per PR; an assignee a person sets is never replaced. With no `reviewers` (or none left after
  removing the author) the owner is "unassigned" and the move is never dispatched.
- `reviewer`: before the PR's first counting review, its first requested reviewer (GitHub's
  "Reviewers" field; team requests are ignored), with the same rotation when nobody is requested.
  The author's Bton requests the pick's review on GitHub, once per PR; a request a person made is
  never replaced, and the assignee field is never touched. From the first counting review on, the
  move is a **re-review** and belongs to whoever wrote the latest counting review (not a decision,
  and never the PR's author, whose own reviews a `quick fix`-like tier may count): the reviewer
  who wrote the findings checks the `## Fixed:` or the push that answers them. GitHub ends a
  user's request when they submit a review, and Bton files a GitHub review with every review
  comment, so the requests still standing after a round are older ones and say nothing of who
  reviewed. A re-review moves to someone else only through a review request made after that
  review: a Take it, a Give to, a handover after `stale.handOverHours`, or a person asking for a
  review on GitHub. With several such requests, the newest wins. That move adds the new request
  and removes no other one; a pending request of the same login is withdrawn and made again, so
  that GitHub records a new request event (if the second add fails twice, that person's request
  is gone and the press reports the error). Bton reads the dates from the PR's last 100
  review-request events; a request it cannot date does not move a re-review, so past 100 newer
  events a moved re-review goes back to the reviewer who wrote the findings. The author's Bton
  reads the PR again under its lease before it requests the rotation's pick, and writes nothing
  once the PR has a counting review. Use `reviewer` where the team reads
  "assignee" as "owns the PR" rather than "reviews it".
- `approver`: whoever wrote the latest counting review or decision on the PR, whatever its
  verdict; nobody while there is none. Made for the merge, where it differs from `reviewer` in two
  ways: it follows a decision too, and no review request moves it. With `"move": "merge",
  "when": ["approved_current_head"], "who": "approver"` the approval and the merge are one
  person's, on every Mac, as "merge on approve, by whoever approved" says. Never taken: Take it
  changes an assignment, and an approval is nobody's to reassign.
- any other string: that login.

A move is **mine** when its owner equals this Mac's `gh` login, ignoring case.

**Switching to `reviewer` while some Macs run an older Bton.** A Bton before 0.14.0 reads a `who`
it does not know as a login, so `who: reviewer` stalls its moves. Write
`"who": "assignee", "owner": "reviewer"` instead: a Bton from 0.14.1 on reads `owner` in place of
`who` (same shape, one value or per tier), an older one reads `who` and ignores `owner`. In the
meantime the older Macs assign the rotation's pick and the newer ones request that pick's review:
the same login on a PR nobody touched by hand, so the move is the same person's on every Mac. An
assignee or a request a person set, or a Take it (which changes only its own field), can split the
owner between old and new Macs for that PR until the fields agree. Once every Mac has updated,
move the value into `who` and drop `owner`.

**Take it.** A dispatchable move whose `who` for the PR's tier is `assignee` or `reviewer`, owned
by someone else (or by nobody), can be taken from its row: under the PR's lease, and only if a
fresh read still shows the owner the row showed, Bton makes this Mac's login the PR's only assignee
(`assignee`) or only requested reviewer (`reviewer`, where the row's button reads "Review here";
never offered to the PR's author, whose review GitHub refuses to request; on a re-review it adds
this Mac's request and leaves the others, as `reviewer` above says) on GitHub and starts the
move here. Every Mac then reads the move as this one's; a teammate's Bton that read the
PR just before and is already starting the move may still run it first, and then this Mac's start
finds the move done. A repo with **Take teammates' moves automatically** on (Settings > Repos, needs
"Start the flow's moves"; `takeMoves` in the config) does this on its own each sync for every move Take it could take, at most two PRs a sync,
once per PR, owner, move and head, and without `BTON_PRESSED`. It never takes a `reviewer`
re-review, which stays with the reviewer who wrote the findings until a person moves it. It is not
offered when the move would then be one the author can't clear, nor for an `author` or named move,
which no assignment changes.

A move whose `when` has `no_review_or_response_newer`, on a tier where every `reviews` entry has
`"notByAuthor": true`, can't be cleared by the PR's author. When its `who` is `assignee` and the
author is in the Assignees field, the author is passed over: the next assignee owns the move, or,
with nobody else assigned, the rotation's pick, whom the author's Bton then adds as an assignee
beside the author. Only when nobody is left (no other assignee and an empty rotation), or when its
`who` is `reviewer` and the author requested their own review, does the move stay on the author:
Bton shows it as needing another reviewer and never dispatches it, since the agent's review would
be posted as the author and ignored. Every other move, and a tier that counts the author's review,
keeps the first assignee as before.

## Dispatch

```json
"dispatch": {
  "review": { "agent": { "quick fix": "codex", "feature": "claude" }, "prompt": "...", "post": "comment",
              "helpers": ["codex"], "timeoutMinutes": 60 },
  "fix": { "agent": "claude", "prompt": "..." },
  "merge": { "command": ["gh", "pr", "merge", "{number}", "--squash", "--match-head-commit", "{head}"] }
}
```

- `agent` names an entry in this Mac's `agents` config. A Mac without that entry never starts
  the move.
- **A review waits for CI.** A `review` with a dispatch entry does not start while a check on
  the PR's head is still running, or while a check named by any `checks_green:` in the flow is not
  yet on the head (a workflow queued but not registered in the seconds after a push): the row
  says `review · waiting for gate`, nobody's agent runs, and it is not counted as waiting on
  you. The review starts at the sync that reads every check complete. A red check is complete:
  the review still says what the code needs. A flow that names no check cannot tell that gap
  from a repo without CI, so a head with no checks is held as `checks to register` for two
  minutes after the PR last changed and reviewed after that. Name only checks that run on every
  PR of the base: a path-filtered workflow that never appears on some PR holds that PR's review,
  as it already held its merge, for good. A review without a dispatch entry (a person's) is
  never held, and no other move is. A review run by a schedule's agent is held by its playbook:
  a PR whose checks are still running is not eligible work.
- **A rule held only by its checks says what it waits for.** Where no rule gives a PR a move and
  one holds but for its `checks_green:` checks (an approved PR whose gate is still running, or
  is not on the head), the PR has no move: nobody is assigned, nothing starts, and nothing is
  posted or pinged. Its row says so in a dashed pill, `merge · waiting for gate`, with a named
  check that is already red beside it; the log has one line for each head that waits
  (`owner/repo#12: merge waits for gate`), and `bton moves` prints the same after the `-`. The
  move is due at the sync that reads every named check green. A named check that never appears
  on the head (a path-filtered workflow) is waited for without end, and now the row names it.
  A head with more checks than Bton reads (50) says `merge · too many checks to read`: no wait
  ends that one, and the move is a person's on GitHub.
- **A red check shows on its row, whatever the move.** Any PR whose head has a check that ran
  and failed (not one skipped or neutral) carries it beside the time, and a click re-runs the failed workflow on that commit. Moves are
  tried in order, so a `checks_red` move (a CI fix by the author) placed after `review`, `fix`
  or `decide` waits until none of those hold: put it right after `resolve` to have a red head
  fixed before anyone reviews it.
- **A `checks_red` move runs once per head, after one re-run of the red check.** A move whose
  every rule waits on `checks_red` and on no review predicate reads the check on the head, not
  a review: its key carries no round, so a review or a decision on the same commit does not
  start it again. Before its first run on a head, Bton asks GitHub to run the head's failed
  workflows again, once per head (`~/.bton/reruns.json`), and the move waits for that run: green
  ends it there and is recorded as a flake, red again starts the agent, which then reads a
  failure that reproduced. A check GitHub will not re-run (one from outside Actions) goes to the
  agent at once. A person's Start skips the re-run. The agent itself can never re-run a check.
  Only a check that failed on its own (failure, error, timed out, startup failure) and then
  passed on the same head is a flake; a cancelled, neutral, skipped or stale read before the
  green is not. A flake puts `flaky:<check>` on the PR only where `flakeLabels` is on in the
  config (the repo's switch "Label flaky checks on PRs"): on by default for the repo's owner,
  off for a teammate.
- **A review of a head that moved is dropped, not posted.** A push while a review agent runs
  makes its review nobody's: a sync that reads the new head stops this Mac's review of the old
  one, and a review that finishes before that is posted only after one more read of the PR's head
  shows it unchanged. Either way nothing is posted, no round is counted, and the job ends with
  `head moved from <old> to <new> during the review; nothing posted`, which needs no supervisor:
  the new head gets its own review at the next sync. A head GitHub will not confirm posts nothing
  either (`could not confirm the head before posting`), and that job can be retried.
- `prompt` may use `{repo}`, `{number}`, `{head}`, `{base}`, `{issue}`, `{tier}` (the PR's tier, floored by
  `tier.paths`). Nothing else is
  substituted: PR and issue text never goes into a prompt or an argv.
- **Services first.** Before any job of a repo starts, Bton asks each URL with an explicit port in
  the repo's environment (Settings > Repos: `DATABASE_URL`, a Redis) for a TCP connect, two seconds
  at most. One that does not answer (refused, timed out, a name that does not resolve) holds every
  job of the repo for that sync, pressed picks included, with the reason on their cards: "nothing
  answers at 127.0.0.1:55439; start the service (Docker?) and Bton goes on". Text-only jobs
  (decisions, drafts, New issue turns) still start. The owner gets one notification per outage, and
  the panel shows the hold under its header for as long as it lasts; the log says when it starts and
  when it lifts. A held repo takes no teammate's move, neither on its own (`takeMoves`) nor on a press
  of Take it, which says why: a review taken onto a Mac that cannot run it waits for as long as the
  outage does. The build of an issue I already claimed that
  the hold keeps from resuming says so on the issue, once per waiting build and with no host, port
  or variable in it: the issue stays claimed and the build resumes in its worktree when the service
  answers. That comment is a notice, like a stale ping: it starts no round, asks nobody and leaves
  the stale clock alone. The next sync where the service answers starts the jobs; a job already
  running is not touched.
- **Feature context.** When the repo has a `.bton/features.json` that loads, every agent job gets
  `feature-context.md` in its scratch directory: what the registry knows about the PR or issue (the
  feature it links, or the features and areas whose paths the PR touches; area, paths, merged PRs
  with their titles and dates, open issues; the map of areas) so the agent reads one page before
  searching the tree. Bton appends one line of its own to the prompt naming the file; when the
  registry links the work to exactly one feature and the move edits the PR (not a review, not the
  supervisor), the line also asks for `Feature: <id>` in the PR body, which the registry job then
  links as hard evidence (`why: feature`). Everything but that id travels as data. Every agent job,
  Claude and codex alike, is told its scratch directory and the code graph line in the task text,
  never in the system prompt: both change from job to job, and the system prompt is kept the same
  so the prompt cache can reuse it. The code graph of a repo with the switch on carries the repo's memory: under
  `memory/` beside `graphify-out` in every job's tree (a link to `~/.bton/graphs/<owner>__<repo>/memory`)
  are one Markdown file per issue (`memory/issues/<n>.md`, body and comments, so a `## Decision:`
  comment is found by its heading), per PR (`memory/prs/<n>.md`, with reviews and files) and per
  item Bton ran jobs on (`memory/jobs/<item>.md`, this Mac's reports). Every sync writes what
  changed on GitHub since the last one (the first export reaches 180 days back, 600 items a side
  at most) and graphify indexes the files at the next rebuild: when the branch moves, when a Bton
  upgrade changed what the graph holds, or when the memory is newer than a graph built 30 minutes
  ago or more. The graph line tells the agent how far the memory goes, to the minute; the live
  thread of the job's own item is injected as before. A body that carries a value of the repo's
  environment is never written. The folder and `graphify-out` are kept out of git through the
  clone's `info/exclude`; graphify honours that file too, so the build tree carries a
  `.graphifyignore` with `!memory` (also excluded) that takes the folder back in.
- `"post": "comment"`: Bton posts the agent's final message as a PR comment, only if its first
  line is a review (rules above) naming the commit the job was given, the PR's head when it
  started, by its id or the start of it. Where it gives fewer than 40 digits Bton writes the
  whole id in their place ("Reviews"); a first line that names another commit posts nothing.
- `command`: an argv run instead of an agent (merge, or a review), in a fresh worktree of the base
  (the base branch, never the PR's head, so a PR cannot rewrite the script that reviews it). A move
  takes a `command` or an `agent`; both only when `agent` is given per tier, and then the tiers
  without an agent run the command (a `docs` tier's review script beside the agents of the other
  tiers). Since the worktree is at the base, a review script reads the PR from its head:
  `git fetch origin {head}`, `git diff --name-only {base}...{head}`, `git show {head}:<path>`.
  After the
  checks, right before the command, Bton re-reads the PR on GitHub and runs it only if the PR is
  still open at the head the move started on (`{head}`); a moved head, a closed PR or a failed
  read fails the job and nothing runs. The command should still pin that head
  (`gh pr merge {number} --squash --match-head-commit {head}`) to close the seconds between the
  read and the merge. A team's own merge script must do the same: pass it `{head}` and have it
  refuse any other head.
- A command on a move with `"post": "comment"` is a review command: it gets `BTON_OUT`, a file
  path, and writes the review there. Bton posts it under the same rules as an agent's final
  message (first line a review heading of the PR's tier naming the current head; anything else
  fails the job and posts nothing). Exit 0 posts; exit 2 means "unavailable here" (a tool this Mac
  lacks): nothing is posted, the job shows `waiting: ...` and runs again after 30 minutes (at once if you press it), so a
  Mac that has the tool takes it; any other exit fails the job. Pass the PR's head and tier to the
  script with `{head}` and `{tier}`.
- `bton docs-review {number} {head} {base} {tier}` is the review command Bton ships for the
  `docs` tier, so no team writes one: a policy check, not a judgment. Every changed file of the
  PR (against the base as merged) must be under the tier's `only` globs (else any `*.md`),
  non-empty UTF-8, with no secret-shaped string (GitHub and API tokens, AWS keys, private key
  blocks; the finding names the line, never the match), no invisible character (zero-width,
  bidi, soft hyphen, BOM) and no relative markdown link to a path missing from the PR's tree
  (code blocks and spans are skipped; reference-style links are not checked). Any finding is
  `changes` with one line per finding; none is `approve`. `bton` in a command resolves to the CLI
  inside the app bundle first, so a flow never needs a path. A team with its own policy points
  `command` at its script instead, under the same contract.
- `helpers`: up to three agents of this Mac's `agents` config that a Claude agent may ask for a
  second opinion through Bton's `ask` tool (`mcp__bton__ask`). Bton runs the helper itself,
  outside the agent's sandbox, Claude and codex read-only (any other program as its template
  says): an agent cannot run codex from its own Bash, since the
  sandbox keeps codex from its service. A helper missing on this Mac is skipped with a note in
  the job's log. Write the prompt to say "ask codex", not "run codex".
- `timeoutMinutes`: default 60. Each of the flow's `checks` run before the move gets the same
  allowance on its own; check time does not use up the command's or the agent's.
- `checks`: absent or `true`, the flow's `checks` run before the move (`beforeSession`, or
  `beforeMerge` for `merge`). `false`: none run; a `resolve` agent works on a PR that conflicts
  with its base, which a merge check such as `git merge-tree` refuses. A list of argv: the move's
  own gates run instead of the flow's, in order, with the same placeholders as `command`, the
  same environment, time allowance and receipts (a gate that passed on this head for another
  move is not run again). Gates are chosen per move because a lint or type check that stops a
  review before it spawns must not stop the `fix` move from repairing what it found.
- `proof`: optional, a list of argv with the same placeholders as `command`, run in the worktree
  after the checks and before the agent. Each must fail there: one that passes already shows
  nothing to fix, and the job is refused with "proves nothing: `<argv>` already passes on
  <head>" (the supervisor escalates it: sharpen the issue or the findings, then Retry). After
  the agent pushed, every proof runs again in the same tree; one still red fails the job with
  "proof still red", and the new head's own move runs it before its agent. A proof that cannot
  run (a program this Mac lacks, a timeout) fails the job as "proof: ..." and is never read as
  red or green. `["bun", "test", "--filter", "{number}"]` on a `fix` move is the usual form. An
  empty argv is refused when the flow loads.

A move is dispatched only when it is mine, has a `dispatch` entry, the PR targets `base`, and
the PR's author is `OWNER`, `MEMBER` or `COLLABORATOR` on the repo.

A move runs once per head on any Mac, whether it succeeds or fails. One review runs a second
time: when your own latest review approves the head by the start of its id (an older Bton posted
the reviewer's text as it was, or you typed it), it counts for no commit ("Reviews"), and the
PR's move, when the rule that gives it names `no_review_or_response_newer`, runs once more on
that head, so that Bton posts the whole id. That is one more run per review round (someone
else's review opens a round), never a third in the same round. When a failure's cause is
fixed (a missing variable, a down database), Retry on the failed or stopped job in the Jobs tab
runs it again on the same head, first in line, if it is still the PR's move. A PR move put
first in line here that another Mac already ran on that head leaves the line, and the log says
`<move> not started: it already ran on this head`.

A `fix` run by an agent must push: one that ends with the head where it was fails as
`ended without pushing`, with Retry like any failed job. One such run gets no Retry: the review
waits for something no change to the branch can supply (another person's approval or decision,
facts the job cannot read, such as production data), so the same run on the same PR ends the
same way. Bton asks every fix agent to end its final message, in that case only, with one last
line, `## No push can clear this: <what the review waits for>`, and to post no comment that
starts with the flow's `fixed` heading (it would ask for the review again). The job then fails
as `no push can clear the review: <reason>`, the reason being the agent's own sentence as one
line of plain text, at most 200 characters. The PR's row gives that reason on a grey line,
`No push can clear the review: <reason>`, with the job's report a click away; its pill is a
quiet chip, not a button, and its menu has no Run Next. Neither the row nor the Jobs tab offers
Retry, nor does the supervisor retry it. Retry comes back when the PR
gets a comment newer than the job, which may be what the review waited for: the comment counts
from the first read that shows it on the row, a sync's or the lists' read between two syncs.
The row then gives the reason on the red line of a failed run, with Retry; a row whose fix is
not this Mac's to start keeps the grey line. A new head or a
review by someone else is a new key and starts the fix by itself, as always. The line is the
agent's word, and the agent reads the PR's text, so it decides one thing, whether Retry is
offered: it counts only as the last line of the final message and only when the head is
confirmed where it was. A head that moved is a fix whatever the report says, and a head that
could not be read stays `could not confirm the push`, with Retry.

A PR row carries one pill, the PR's move and who has it ("review · lee", "fix · unassigned"),
and when the move is mine and this Mac's agent would run it, the pill is the button and reads
what it does: **Merge**, **Review**, **Retry fix**, **Fix again**. A PR of mine that GitHub
reports mergeable shows **Merge** only when `merge` is its move (the flow has a `merge`
dispatch, the PR is not a draft, targets `base` and its author is trusted): it runs that
dispatch (the repo's merge command and its checks decide), and a push before it starts cancels
it. GitHub's mergeable says nothing about the review a PR still waits on, so a `review` or
`fix` move never offers Merge. A merge already asked for (the row's Merge, a Retry on its failed
merge, the supervisor's retry of one, and that retry put back in line after a restart, for two
hours) runs only while `merge` is still the PR's move at the sync that would start it, judged
on what that sync read. A rejection that landed while the ask waited behind a busy agent, a
check that is no longer green, any earlier rule that holds, or a flow that lost its `merge`
dispatch drops it, and the log says
`merge not started: the flow does not ask for a merge on it now`. The ask decides who starts a
merge that is due and that it goes first, on a PR of mine also one the flow gives to the
reviewer; it never decides that one is due. An ask that is dropped takes its press with it: the
PR's next move (the fix that follows that rejection) starts as the flow's own, without
`BTON_PRESSED`, and a session watching the PR holds it. A newer request a person makes for the
same PR (Run next, Take) replaces an older ask, so it is never dropped in its place; a retry
nobody pressed now (the supervisor's, the sync's own take) leaves the ask and its press
together. **Fix conflicts** is the one button beside the
pill, since a conflict holds every move, and it runs at any move.
A move that ran here on this head and succeeded while it is still
the PR's move changed nothing (the fix agent found nothing it could fix, and said why): the row
says so with the job's report a click away, and the pill offers the move again.

A PR I authored that GitHub reports conflicting is resolved by Bton itself, whatever its move,
once per head and without the flow's checks: the flow's `resolve` dispatch when it has one,
otherwise the `fix` agent, or else the `review` agent, with Bton's own prompt (merge the base in, resolve keeping both
sides' intent, test, push). Settings > Repos turns this off per repo; the
row's **Fix conflicts** then starts it. Either starts the move now, first in line, and
again when it failed or was stopped on this head on this Mac (a failure on another Mac is
retried there). A `resolve` move that fails waits for a new head or one of these buttons:
it never loops.

**A PR its author's own session watches.** The session that wrote a PR and waits on it (lexito's
`/lexito-watch`) answers its reviews itself, with the context the PR was written in. It marks the PR
with `bton watching <owner/name> <pr> --for <seconds> --as <holder>` (at most 6 hours, renewed as it
goes) and `--stop --as <holder>` when it lets go; the PR stays held while any holder's mark is live.
While it is held, Bton starts no agent of its own that works on that PR's branch, on a PR of mine: no
`fix`, no red-gate fix, no automatic resolve, no supervisor retry of one. Moves that only post a
comment (a review, a decision) and command moves (the merge) run as before, and a person's press (Run
next, Fix conflicts, Retry) starts the move anyway. The mark is read when the sync plans and again
under the PR's lease right before the agent starts, so a session that marks the PR and then checks
the lease (`bton lease check <owner/name> pr-<n>`) before touching the branch always sees a job that
got there first, and Bton always sees the mark that did. The mark is a file under
`~/.bton/watching/` on this Mac, which is where the author's moves run; a mark that cannot be read,
or a directory that cannot be looked into, holds the PR (two writers on one branch cost more than a
late fix), one past its time does not, so a session that died lets go within the time it set.
`--stop` on an unreadable mark fails and leaves it, since it may hold another session's line; marking
again replaces it. A supervisor's retry of a move a person pressed is not a new press and waits too. The
PR's row says "your session is on it" while its move waits for the session, and the log says once
per head which move was left to it. A renamed repo is matched under both names: the one in Bton's
settings and the one in the PR's URL.

### Issues that stay open

```json
"keepOpen": { "labels": ["verify:prod"] }
```

GitHub closes an issue when a PR whose body says `Fixes #n` (`closes`, `resolves` and their
forms, `#n`, `owner/repo#n` or the issue's URL) merges into the default branch, whatever the
issue's labels say. With `keepOpen`, right before the `merge` command and after the head and
checks reads, Bton asks GitHub which issues the merge would close (GitHub's own reading of the
body, not Bton's) with their labels; for an issue carrying one of these labels the keyword
becomes `Refs` (`Fixes #673` -> `Refs #673`, the `#n` kept, so the PR still names its issue),
the body, read again at that moment, is saved back, and GitHub is asked once more: an issue it
would still close refuses the merge, as does a read or a save that failed, each with its reason
in the job, and nothing runs. The job's log names the issues kept open. Only the PR's body is
rewritten: a commit message that says `fixes #n` closes the issue on merge whatever the body
says, so a team that keeps issues open writes `Refs #n` in its commits too.

## Intake

`intake` lets a Bton take an issue nobody has, so a `stage:ready` issue does not wait for someone
to start it by hand. A repo takes issues when it starts its moves (Settings > Repos, "Start the
flow's moves") and its flow has `intake`; the Issues tab lists every ready issue of every watched
repo, taken or not, and every `stage:in-progress` issue with who has it, so nobody starts what a teammate
(with Bton or not) already works on. All of it shows whatever is configured.

```json
"intake": {
  "search": ["repo:{repo}", "is:issue", "is:open", "no:assignee", "label:stage:ready"],
  "priority": ["priority:high", "priority:medium", "priority:low"],
  "claim": [["gh", "issue", "edit", "{issue}", "--repo", "{repo}", "--add-assignee", "@me",
             "--add-label", "stage:in-progress", "--remove-label", "stage:ready"]],
  "worktree": ["bash", "scripts/wt", "new", "issue-{issue}", "{type}"],
  "worktreePath": ".worktrees/issue-{issue}",
  "type": { "default": "feat", "labels": { "bug": "fix", "docs": "docs", "chore": "chore" } },
  "agent": "claude",
  "prompt": "Implement issue #{issue} of {repo} ...",
  "timeoutMinutes": 120
}
```

- **Which issue.** `search` is checked against the issues Bton already read, not sent to GitHub.
  It understands `repo:`, `is:issue`, `is:open`, `no:assignee`, `label:<name>` and `-label:<name>`;
  any other term (or a label with a space) means nothing is taken, rather than something the search
  would have left out. The issue's author must be `OWNER`, `MEMBER` or `COLLABORATOR`, like a PR's.
  The most urgent first by `priority` (labels, first is most urgent; an issue with none goes last),
  then the oldest. `no:assignee` is how a person working by hand keeps an issue from Bton: assign
  yourself.
- **When.** One intake job at a time per repo, after the repo's PR moves and schedules have had
  their turn, and only while `caps` allow it: my open PRs in the repo under
  `openPullRequestsPerDeveloper` and all its open PRs under `openPullRequestsTeam`.
- **How.** Under the issue's lease (`issue-<n>`), Bton reads the issue again; if it is no longer
  what `search` finds, nothing starts and the key is not used up. Then it runs each `claim` argv in
  the clone, so the issue leaves the search before the lease is released (a claim that fails stops
  the job before any worktree), then `worktree` in the clone, and starts `agent` in `worktreePath`
  with `prompt`. A `worktreePath` that already exists is someone's work: the job fails and touches
  nothing, unless the tree is empty (no uncommitted change, no commit beyond `origin/<base>`), the
  leftover of a run that handed the issue back, which is reused. The job's key carries the issue's
  round, the time of its newest comment: an issue handed back (to `stage:spec`, with a comment
  saying why) and set ready again after a ruling is new work, started again; one nobody wrote on
  since its job ran is not. A retry runs under the failed job's own key, so a comment written
  while the agent worked does not strand an issue that is already mine. `{issue}`, `{repo}`, `{base}` and `{type}` (the first of the issue's labels `type.labels`
  maps, else `type.default`) are the only substitutions; issue text never reaches an argv or the prompt.
  The New issue screen offers the `type.labels` names in a Type dropdown above the title, so an issue
  written in Bton is created with the label its type needs.
  The feature context above applies: an issue the registry links gets its feature, and the agent is
  asked to write `Feature: <id>` in the PR body.
- **The PR.** Bton opens none: the prompt tells the agent to follow the repo's own process (its
  AGENTS.md, its tier, its tests) and open the PR against `base` when the work is complete, which
  is the point where the repo hands the move to a reviewer. The job counts as succeeded only when
  the branch it worked on has an open PR on GitHub; an agent that exits without one fails the job
  ("finished without opening a PR") and the issue stays visible in the Issues tab with Retry. A
  draft PR succeeds with a note: it is still the author's move. From the PR on, the repo's own
  `moves` take over on the Mac of the PR's author: the reviewer rotation assigns a reviewer, and
  when a review asks for changes the author's Bton runs the flow's `fix` move, so the answer to a
  review reaches whoever worked the issue. A flow should therefore have a `fix` dispatch.
- **The bar.** The agent's scratch directory holds `criterion.md`: the issue's title and body as
  they stood when the job started, stamped in UTC and cut at 12,000 characters. The prompt says
  that file is the bar for the job and that an edit to the issue after it is not part of this
  job, only something to mention in the PR, so a criterion that moves mid-run cannot move the
  work with it.
- **`proof`.** Optional on `intake`, as on a dispatch rule: argv with the intake's placeholders
  (`{repo}`, `{issue}`, `{base}`, `{type}`) that must fail before the agent and pass after the
  PR is pushed, with the same refusals.
- **Once.** Like a PR move, an issue runs once per Bton home and repo. Retry on the failed or stopped job in
  the Jobs tab runs it again: the claim is skipped when the issue is already mine, and an existing
  worktree is reused.
- **How long it runs.** For an issue, `timeoutMinutes` is an idle limit, not a total: the job is stopped
  only after that long with no commit and no change in its worktree, and never runs past 8 hours. A job
  stopped that way keeps its worktree, and Retry resumes it.
- **Which agent, model and effort.** The flow names the agent; this Mac decides how it runs. Settings >
  Repos > Issue work takes `agent:model effort` (`claude:sonnet medium`) from the agents installed here,
  and Reviewer takes the same for the review moves that post a comment (`codex:gpt-6-astra high`) plus
  rules added to the review prompt. Claude gets `--model` and `--effort`; codex gets `-c model=` and
  `-c model_reasoning_effort=`. Neither is in the flow: models differ per machine.
- **Take.** A ready, unassigned issue in the Issues tab has a Take pill: the next sync claims it and
  starts the job first in line, also where the repo does not start its moves. It skips the PR caps like
  Retry and passes every other gate.
- **A job that dies with Bton.** An issue's job that ends because Bton or its Mac went away (no exit
  status, a lease lost while Bton was down, or Bton stopping before the agent started) is marked to run
  again at once, in every repo, whether or not it starts its moves: the next sync resumes it in its
  worktree while the issue is still assigned to you. A job that failed on its own (the agent exited with
  an error, timed out, or opened no PR) is not: it waits for Retry.
- **Limits.** The caps count open PRs, and a job's PR does not exist until the agent opens it, so
  Bton instances on several Macs that sync at the same moment can each start one issue and briefly
  exceed `caps` by the number of Macs. `claim` should be a single command: a multi-command claim
  that fails half-way leaves the issue neither ready nor mine. The read is the 50 newest open issues
  plus the 50 newest at each of `stage:ready` and `stage:in-progress`; more ready issues than that
  and the oldest are not seen. Every open issue at no settled stage (not ready, in progress or in
  review) is read too, through GitHub's search, 100 a request and up to 1,000, so the Triage tab
  lists all of them however old. Load more in the Triage tab makes the read one page (50) longer, up
  to 10 pages, and the search in the issue tabs asks GitHub across all open issues, display only. Retry (the owner's press) does not wait for the caps.

## Issue moves

An issue nobody has scored or planned waits for a person, and a backlog of a hundred such issues
waits forever. `issues` gives open issues moves of their own, the way `moves` gives PRs theirs:
tried in order on every open issue, the first whose conditions hold is the issue's move, and the
move's `dispatch` entry runs it. The moves are Bton's triager hat (Settings > Agents > Hats):
`triage` scores an issue with the Triage tab's three questions, `stage` turns a scored issue into a
plan ready to build or a question to a person, `restage` reconciles an issue the process lost. The
flow says when each applies and may give it the repo's own prompt; Bton says how it runs, what it
may touch and what counts as done.

```json
"issues": [
  { "move": "triage", "when": ["no_label:priority:", "no_assignee", "author_writes"] },
  { "move": "stage", "when": ["label:priority:", "label:stage:triage", "no_assignee", "unassigned_ready_under:3"] },
  { "move": "stage", "when": ["label:stage:spec", "no_assignee", "quiet_hours:48"] },
  { "move": "restage", "when": ["label:stage:review", "no_open_pr", "quiet_hours:24"] }
],
"dispatch": {
  "triage": { "agent": "claude", "timeoutMinutes": 15 },
  "stage": { "agent": "claude", "prompt": "Stage issue #{issue} of {repo} as docs/TRIAGE.md says." },
  "restage": { "agent": "claude" }
}
```

- **Which issues.** The predicates are over the issue as the sync read it: `label:<name>` (a label
  equal to the name, or starting with it when the name ends in `:`, so `label:priority:` is any
  priority), `no_label:<name>`, `no_assignee`, `assigned`, `author_writes` (an owner, member or
  collaborator opened it, as intake requires), `open_pr` and `no_open_pr` (an open PR of the repo
  names the issue as `#n` in its title or body), `quiet_hours:<n>` (no comment by anyone but the
  triager, and no opening, for that long: an issue the triager just capped at `spec` does not wait
  the stage rule's quiet time for its own comment) and `unassigned_ready_under:<n>` (the repo has fewer than that many unassigned
  `stage:ready` issues: the stage move stops promoting once enough work is lined up). Text that is
  not a predicate makes the flow invalid, unlike a PR move's: a typo must not leave every issue
  with no move. A move name is one of the three, listed once, not also a PR move, and has a
  `dispatch` entry with one agent for every tier (an issue has no tier) or a command; a move may
  appear in several rules with different conditions (a stage rule for scored issues and one for
  quiet spec issues). When the flow has issue moves, the repo's open issues are read ten pages
  deep (500) every sync, not the newest fifty: the issues nobody looked at are the oldest. A repo
  with more open issues than that keeps its oldest unseen until the backlog shrinks.
- **Which Mac.** The issue moves, the decisions and the issues' stale notices run on the Mac
  whose repo card has "Work the issues here" on, under "Start the flow's moves on every sync":
  on by default for the repo's owner (the login before the slash in the slug), off for a
  teammate, and either can choose (`workIssues` in the config). Off, that Mac shows the issues
  and runs its PR moves. One Mac working a repo's issues is the point: two Macs each staging,
  approving and building the other's output is a loop with nobody in it.
- **Which one first.** The issue of the earliest rule, the most urgent by the intake's `priority`
  (Bton's `priority:high|medium|low` without one) and then the oldest. One new issue job per repo
  per sync, after the PRs, the intake and the decisions; one running per repo at a time; at most
  20 started per repo in a day, every move together, so a flow that misfires costs that many runs
  before someone sees it, not a night's worth. These counts are this Mac's: two Macs that start the
  repo's moves each keep their own, and the lease keeps them off the same issue.
- **Once per round.** The job's key carries the issue's round for these moves: the time of the
  newest comment that is not a triager's. Every comment the triager posts ends with the hidden
  line `<!-- bton:triager:<move> -->` (an HTML comment naming the move: nothing shows, and a repo
  that forbids agent attribution in its issues keeps its rule), and a comment carrying that line makes no new round, whichever Mac and login posted it: the move never runs again on its own output, nor
  on a teammate's Bton's. A person's comment does make a new round, the owner's own answer under
  the same login included, and so does a hand-back with a word. A person who demotes an issue by
  label alone (ready back to spec, no comment) is left alone: no round changed. Retry on a failed
  job in the Jobs tab runs the same key again. Under the lease (`issue-<n>`, the one intake and
  decide use, so no two Btons work one issue at once), before the agent starts, Bton reads the
  issue again and does not start on one closed, one that no longer meets the rule's conditions, one
  with a person's comment since the read (the next sync keys it anew), or one a triager wrote on for
  the same move in the last six hours and nobody answered since, which is another Mac's run that this
  Mac's read came before; a person's answer after the triager's comment ends the wait, and a triager's
  comment for another move (triage just before stage) holds nothing. An issue that wait would refuse
  is not picked in the first place, so it never stands in front of the eligible ones. A key whose lease history
  says another Mac already ran it is remembered as run until Bton restarts, so the next issue gets
  its turn.
- **What the agent does.** `agent` must be a Claude Code agent: the job's tools are denied as a
  decision's are (`gh issue close|reopen|delete|transfer|lock|pin|develop|create`, every `gh pr` and
  `gh repo`, `git push`), which only Claude Code enforces, and a restage may close, which is what
  reconciling a lost issue sometimes means. It runs in a worktree at `base` with the issue and
  its comments in a file, never in the prompt, and the triager hat's playbook: its core, then a
  paragraph on what the core's PR steps mean on an issue (the code graph and the repo's memory
  asked before the tree, naming the issue; one comment per move; a person's comment since the
  read stops the job), then the move's section, which says what each move writes. The feature
  registry's context for the issue is attached as it is for a PR, when the repo has a registry. A `prompt` of the flow's replaces Bton's line naming the issue and
  the move; `{issue}`, `{repo}` and `{base}` are filled in. `timeoutMinutes` defaults to 20. A
  `command` runs instead of an agent in the trusted base worktree, with the same fills.
- **Triage.** The agent answers the Triage tab's three questions (impact, urgency, could someone
  start today) with the number of an option, from evidence (the thread, the code, the repo's docs
  and registry, what shipped), names the product goal the issue serves in a line, posts one comment
  with the answers and the evidence, and ends its final message with `Impact: n`, `Urgency: n`,
  `Start: n`, `Goal: ...`. Bton scores the answers exactly as a click in the tab would and sets the
  `priority:` and `stage:` labels itself, so the labels an agent sets are the ones a person would
  have, with one cap: triage never sets `stage:ready`. A clear plan scores its point and the issue
  goes to `stage:spec`; `ready` is the stage move's, after the plan the process asks for, since
  intake builds a ready issue unattended. The job's detail says the labels and the score.
- **Asking a person.** When the evidence to answer is missing, or a question is the owner's in
  person (product scope, pricing, a promise in copy, a legal page, a new public endpoint, anything
  the repo's process reserves; a high-risk area), the agent does not guess: it posts the specific
  question, naming who answers it, sets `stage:spec` (a restage too, since the Triage tab lists
  no issue in review), and ends with `Question: ...`. The issue then shows "asks you" in the
  Triage tab with the question under it, and stays there until a person answers; the answer is a
  new round, and the move runs again on it. A posted question wins over answers in the same
  report: a report that quotes earlier answers and ends by asking leaves the issue to the person.
- **Done means seen on GitHub.** A job succeeds when its answers set the labels, when it posted a
  question, when the issue's labels or comments changed under its login, or when it ends with
  `Unchanged: <why>` (a plan already complete is staged once). One that did none of these fails,
  with that as the reason, so a prompt that produces chatter and no change is a red job, not a
  quiet one. A GitHub that cannot be read back fails the job too.
- **Where it shows.** The Triage tab's row of the issue is the job: it glows while the triager
  works, says which move and that a click watches it; a failed move says so with Retry in Jobs.
  The repo card's flow summary lists the issue moves with their conditions.

## Deciding issues

A team's issues wait on their owner more than on anyone: a question in a comment, a hand-back to
`stage:spec`, a `bton handoff`. The Issues tab shows these asks with Draft reply, which writes the
answer for the owner to post. With `decide`, the owner's own Bton answers them, so the team is not
blocked while the owner is away:

```json
"decide": { "by": ["lead-dev"], "except": ["high-risk"],
            "table": { "names": { "Dani": "lead-dev" }, "open": ["open"] } }
```

- **Who.** Only a Bton signed in as one of `by` decides, and only in a repo that starts its moves
  (Settings > Repos). Everyone else's Bton shows the ask as before. `agent` must be a Claude Code
  agent (Settings > Agents): the denied tools below are its settings, and another agent would
  run with none.
- **Which asks.** The ones the Issues tab lists for the owner: the newest comment or the body of an
  open issue asks them, and its author has write access. With `table`, an issue whose body keeps a
  Decisions table (`| D-n | decision | ... | who | date |`, whatever the columns between) asks the
  owner too when a row's Date cell is empty or starts with one of `open` (`open` when unset) and
  its Who cell names the owner's login, or a name `names` maps to it (`Dani`), as a whole word; a
  row with a date is decided whoever it names. A mention that is not answered still comes first.
  The table ask is keyed on the open rows' text, so it runs once per wording: an edited or decided
  row is a new ask, a comment is not, and the tab shows "D-3 open for you in the Decisions table"
  until the rows are decided in the body. An issue is skipped when one of `except`
  is a label of the issue (whole, or the value after a `:`, so `tier:high-risk` matches) or what a
  line of its body states: as the line's heading (`High-risk: data deletion`) or as the whole value
  of a marker (`Risk: high-risk`, `**Tier:** high-risk.`, a bullet or a quote too), never a mention
  in prose ("would make this high-risk"), a negated or conditional value (`Risk: not high-risk`,
  `Risk: high-risk if D-1 is option 1`) or a table cell, which left the owner every issue whose
  plan weighed the risk: lexito's high-risk issues keep the owner's own ruling and get a draft only. The read
  carries an issue's first 100 labels, so one with that many is excepted too. Under the lease, before
  the agent starts, Bton reads the issue again (state, labels, body, comments) and does not decide
  one closed or excepted since, nor one with a comment after the ask: the owner's answer, or a
  newer ask, which the next sync reads and keys anew (for a table ask: nor one whose open rows
  changed since the read).
- **One run per ask.** The job's key is the asking comment, so a decided ask is not decided again;
  a new comment that asks the owner something else runs it again. The ask stays in the tab, marked
  "Bton decided", until the sync reads the owner's comment and clears it. A table ask differs in
  both: its key is the open rows' wording, so it runs once per wording whatever is commented, and
  it stays in the tab until the rows read as decided in the body, which the agent is told to write
  and a reply posted from the tab writes too: after the comment and the labels, Bton reads the body
  again and puts "<today>, see reply" in the Date cell of the rows that are still open for the owner,
  so the next sync clears the ask; a row decided meanwhile is left as it is, and a body edit that
  fails says so under the reply, the rows named. Decided means a comment
  of the owner's on the issue since the job started: an agent that exits without one (the question
  needs a fact only the owner knows) leaves the ask to the owner, with its last line as the reason,
  and Draft reply stays. A job that fails leaves the ask with Retry decision.
- **What the agent does.** `agent` (default `claude`) runs in a worktree at the default branch with
  the issue and its comments in a file, never in the prompt, and the issue's feature context when
  the repo has a registry. Its playbook is the decider hat's core and the issue paragraph (the
  code graph and the repo's memory asked first, naming the issue), not the PR decide section,
  whose review table has no place on an issue. It decides the newest open question to
  the owner: where they must choose, it picks one option with the reason and what would have changed
  it, and answers the rest plainly. It records the ruling the way the repo's process says the owner
  does: one comment whose first line starts with `decision.heading` (`## Decision:` when the flow
  has none), the row in the issue's Decisions table, the labels the process sets once a question is
  decided (its label script if it has one). The comment ends with one line saying Bton decided this
  for the owner and a comment from the owner overrules it. It never closes the issue, touches another
  issue or a PR, or assigns anyone, and when the question needs a fact only the owner knows it posts
  nothing and says so in its report. The never is enforced where a tool can be named, not only
  asked: the job's Claude is denied `gh issue close|reopen|delete|transfer|lock|pin|develop|create`,
  every `gh pr` and `gh repo` command and `git push`, on top of Bton's own list; editing another
  issue by number is asked of it, not denied. For a table ask it is told the open rows' ids and to
  write the ruling into the row's cells, the owner's name and the date in Who and Date, so the row
  reads as decided. `prompt` replaces this with the team's own text; `{issue}`, `{repo}`, `{heading}`
  and `{rows}` (the open rows' ids, empty for a mention) are filled in. `timeoutMinutes` defaults to 20.
- **Overruling.** The decision is a comment under the owner's login, so the process reads it as the
  owner's. The owner changes it by commenting: the next ask to them is decided from that thread.
