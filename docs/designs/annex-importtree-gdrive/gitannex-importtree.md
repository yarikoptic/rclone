# `rclone gitannex`: import-only tree support (importtree=yes)

Status: design v2, 2026-12-15. Revised after three independent reviews:
git-annex semantics, rclone codebase fit, and test strategy. Nothing is
implemented yet.

## Goal

Make `rclone gitannex` usable as an **import-only** git-annex special remote
that **mints keys without downloading content**:

```bash
git annex initremote gd type=rclone rcloneremotename=gdrive \
    rcloneprefix=some/folder importtree=yes encryption=none
git -c annex.largefiles=anything annex import --no-content master --from gd
git merge gd/master --allow-unrelated-histories
git annex copy --from gd --to backup   # e.g. typhon; the import remote is untrusted
```

Driving use case: a cron job that keeps a one-way mirror of a shared Google
Drive folder (≈300 files, 73 GB, 133 native Docs/Sheets/Slides, same-named
siblings). Content is offloaded to another remote and dropped locally. All
logic is generic. Drive behavior follows from generic rclone features: hashes,
`Size() < 0`, `fs.IDer`, metadata `btime`, and `Features.DuplicateFiles`.

## Decisions changed by the reviews

| v1 design                                          | v2 decision                                                                                                                             | Why                                                                                                                                                                                                             |
| -------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Export, normalize zip timestamps, hash native docs | **WORM keys** for objects with unknown size or no hash. No export at import time; zip normalization dropped                             | pptx exports differ even after normalization (theme1/theme2 swap; measured: 2 variants in 3 exports, 8:3 in 11); odt/epub add random IDs; upstream rejects backend-specific hacks (AGENTS.md:17)                |
| `IMPORTKEY-FAILURE`/`-SKIP` for problem objects    | IMPORTKEY **never fails** for listed objects (no I/O). Objects that can't be represented are **left out of the listing** with a warning | any IMPORTKEY Failure/Skip → `ImportUnfinished` for the **whole** import (`Annex/Import.hs:719-725`, verified by experiment), so one bad object would stall the cron job forever                                |
| CID `md5:<hex>`                                    | CID `md5-<hex><ext>`, `w1-<id>-<ms><ext>`: no `:`, extension included, versioned                                                        | keys are cached per CID, not per path (`Annex/Import.hs:773`), so without the extension a renamed `.pdf`→`.txt` keeps the old key; `:` forces base64 in the git-annex branch (`Logs/ContentIdentifier/Pure.hs`) |
| Reply `IMPORTREQUIRED` when `importtree=yes`       | Always reply `IMPORTSUPPORTED-SUCCESS`; reply `UNSUPPORTED-REQUEST` to unknown requests                                                 | IMPORTSUPPORTED is sent on every initremote (`Remote/Helper/ExportImport.hs:132`). An unconditional IMPORTREQUIRED would break plain remotes; a conditional one is equivalent to SUCCESS                        |
| New configs queried in `PREPARE`                   | Import configs are queried **lazily** on the first import request, from a separate `importConfigs` slice; still listed in `LISTCONFIGS` | `queryConfigs` asks for every required config: about 40 hard-coded GETCONFIG lines in `gitannex_test.go` would change; initremote rejects configs missing from LISTCONFIGS                                      |
| `rcloneprefix` default `git-annex-rclone`          | In import mode an unset prefix means the remote **root**; `rclonelayout` is rejected                                                    | `configparse.go:31` default makes no sense for a third-party tree                                                                                                                                               |
| Oldest duplicate keeps the name (btime)            | Same, plus defined fallbacks and collision guards (below)                                                                               | btime may be missing (only Drive among `DuplicateFiles` backends has it) and can be set by clients                                                                                                              |

## Verified facts this design rests on

Tags: [src] = read in git-annex HEAD 10.20261026-132 or the rclone master
source; [exp] = shown by an experiment with git-annex 10.20261026 or live
Drive.

- **Keys without downloading.** `IMPORTKEY` (an extension the remote opts into
  via `EXTENSIONS IMPORTKEY`) enables `import --no-content`. In content mode,
  IMPORTKEY is still used, then `RETRIEVEIMPORT`, then verification (`Annex/Import.hs:importordownload`). [src]
- **Retrieval.** `RETRIEVEIMPORT` carries only the name. It is verified
  against the key (`AlwaysVerify`, `Remote/External.hs:459`). git-annex tries
  every known location of a key. [src+exp]
- **Statelessness.** With `-J`, IMPORTKEY, RETRIEVEIMPORT and
  CHECKPRESENTIMPORT may land in processes that never saw the listing. `IMPORT`
  and the request after it always reach the same process. [src+exp]
- **Initremote.** It requires `importtree=yes`; the appendix's
  "exporttree=yes" is a doc bug (`ExportImport.hs:134`). `GETCONFIG
  importtree` works before `PREPARE`. [src+exp]
- **The import remote is always untrusted** (`ExportImport.hs:274`).
  Deletions on the remote mark keys missing. Content of a `--no-content` import
  that changes on Drive before anyone runs `get` is lost, so **copy right
  after import**. [src+exp]
- **Clones** must run `git annex verifyremote gd --safe N` before `get` works. [exp]
- **largefiles.** Rules that inspect content (`mimeencoding`) make
  `--no-content` give up. Size rules misclassify unknown sizes (−1 or 0) as
  small: the file is downloaded and committed to git. [src+exp]
- **MD5E** fails under `annex.securehashesonly=true`; with it unset, MD5E is
  fine. [src]
- **WORM keys are not content-verified** on retrieval, only by size when the
  key has one. [src — to be re-confirmed by a test]
- **Drive exports** of native files are never byte-stable. Timestamp
  normalization fixes docx, xlsx, ods and odp, but not pptx, odt or epub; pdf,
  rtf, txt and csv are stable as-is. [exp]
- **Drive listings** keep every same-named sibling; `walk.ListR` keeps both
  (`fs/list/list.go:204-210`). Path-based `rclone cat` on a duplicated name
  concatenates both, so tests fetch by ID with `rclone backend copyid`. A
  shortcut's ID is `targetID<TAB>shortcutID`; its md5 is the target's. [src+exp]
- **rclone's drive `Put`** updates an existing object even with
  `--no-check-dest`. Duplicates are created by uploading under a temporary
  name and renaming with `moveto --no-check-dest`. [exp]
- **rclone e2e tests skip silently** unless the `rclone` first on `PATH` is
  the freshly built version (`e2e_test.go:skipE2eTestIfNecessary`). [exp]

## Design

### Protocol and modes (`gitannex.go`: only new `case` lines)

- `IMPORTSUPPORTED` → `IMPORTSUPPORTED-SUCCESS`.
- `EXTENSIONS` → add `IMPORTKEY`.
- Unknown requests → `UNSUPPORTED-REQUEST`. Today the remote errors out
  instead; fix this in its own commit.
- In import mode (`GETCONFIG importtree` = `yes`), `TRANSFER`,
  `CHECKPRESENT` and `REMOVE` → `UNSUPPORTED-REQUEST`.
- Every handler is stateless: each request resolves names from scratch.

### Listing (`LISTIMPORTABLECONTENTS`)

`walk.ListR` over `rcloneremotename:rcloneprefix`. For each object it emits
`IMPORTABLECONTENT <size> <name>` and `IMPORTABLECONTENTIDENTIFIER <cid>`.
`<ext>` is the `selectExtension` span of the tree name (see below).

| Object                                                | CID                                 | Key minted by IMPORTKEY (no I/O)                                  |
| ----------------------------------------------------- | ----------------------------------- | ----------------------------------------------------------------- |
| has a hash the backend supports (md5 > sha256 > sha1) | `md5-<hex><ext>` (etc.)             | `MD5E-s<size>--<hex><ext>` (or `SHA256E`, `SHA1E`)                |
| `Size() < 0` or empty hash, has `fs.IDer`             | `w1-<id>-<modtime-ms><ext>`         | `WORM-m<modtime-s>--<id>-<modtime-ms><ext>` (no `-s` if size < 0) |
| neither hash nor ID                                   | `w1-<sha1(path)>-<modtime-ms><ext>` | same form, with the path hash in place of the ID                  |

- `<id>` is the part of the ID before any TAB (the shortcut target). Any
  character outside `[A-Za-z0-9_-]` becomes `_`.
- The size is reported as `-1` when unknown. That has been tested to work for
  tmp keys; document the largefiles caveat.
- **Excluded from the listing** (with a warning): names containing CR or LF,
  and paths with a `.git` component, which git-annex would drop silently.
- `rcloneimportbackend=MD5E|SHA256E|SHA1E` forces the key backend. If the
  object lacks that hash, its key falls back to WORM, logged at debug level.
- **Why WORM for exports:** export bytes are nondeterministic (above), so no
  checksum key could pass verification reliably. WORM needs no export at
  import time, so the 133 native docs cost zero downloads. Its key changes
  exactly when the Drive modtime changes, and `get` works whatever bytes the
  exporter produces. **Trade-off:** no checksum verification and no dedup for
  native docs. A later optional step, outside this PR, could
  `git annex migrate` fetched copies to MD5E.

### Retrieval

- **`RETRIEVEIMPORT <file>`**: resolve the name, then `Open` and copy to
  `<file>` with `PROGRESS`. Errors go back as `RETRIEVEIMPORT-FAILURE <msg>`.
  Example: an export over Drive's 10 MB cap. Only that `get` fails; the import
  is unaffected.
- **`CHECKPRESENTIMPORT <key>`**: resolve the name. For a hash key, compare
  the backend hash. For a WORM key, compare the ID and modtime embedded in the
  key. Transient errors → `CHECKPRESENT-UNKNOWN`.

### Duplicate names (`Features.DuplicateFiles` backends)

- **Same CID at several paths** (multi-parent, shortcuts): nothing special.
  The paths share one key and one annexed object.
- **Several objects with one path, same CID** (identical content, or a
  shortcut next to its target): emit **one** entry under the original name.
- **Several objects with one path, different CIDs:** one object keeps the
  original name, the rest get **`_rclone+<id8>`** before the extension, e.g.
  `archive_rclone+1gRYSx1f.tar.gz`.
  - Which object keeps the name: the oldest by `btime`. If `btime` is missing,
    the oldest by modtime, then the smallest ID. btime is only fetched for
    duplicate groups, because Drive needs `--metadata` or an extra call.
  - `<id8>` is 8 characters of the sanitized ID, extended until it is unique
    within the group.
  - If a generated name equals a real sibling name, extend `<id8>` until it
    doesn't.
  - Backends without `fs.IDer`: list the first object only and warn about the
    rest.
- **Extension span = git-annex `selectExtension`** (`Backend/Utilities.hs:58`):
  - Drop leading dots.
  - Take what follows the first `.`, split it on `.`, then from the end
    `takeWhile` each part is ≤ `annex.maxextensionlength` (default 4).
  - Filter out parts with characters other than alphanumerics or non-ASCII,
    and take at most `annex.maxextensions` (default 2).
  - The filter can make the span non-contiguous: `x.ab.c d.gz` → `.ab.gz`.
    The suffix then goes before the **contiguous** trailing valid run
    (`.gz`), while keys keep git-annex's exact result.
  - The two limits are read with `git config` run in the directory that
    `GETGITDIR` returns.
- **Retrieval of a name that belongs to a duplicate group never uses a plain
  path lookup** (Drive would match more than one object). List the parent and
  rebuild the group with the same rules. Otherwise use `NewObject`.
- Known instability, documented: deleting the oldest object renames a survivor
  on the next import. A file moved in with an older btime takes the name.
- `rcloneimportduplicates=suffix|oldest|newest`: `suffix` is the default.
  `oldest`/`newest` leave the others **out of the listing**, never via
  IMPORTKEY-SKIP.
- Original names and IDs need no extra state; the name is self-describing.
  `SETSTATE` is per key and last-writer-wins, so it is not used. A post-import
  `git annex metadata` helper is out of scope.

### Configuration (lazy `importConfigs`, all listed in `LISTCONFIGS`)

| Config                   | Default       | Meaning                                               |
| ------------------------ | ------------- | ----------------------------------------------------- |
| `rcloneprefix`           | root (import) | subfolder to import; key/value mode default unchanged |
| `rcloneimportbackend`    | best hash     | `MD5E`, `SHA256E` or `SHA1E`                          |
| `rcloneimportduplicates` | `suffix`      | `suffix`, `oldest` or `newest`                        |

Out of scope: zip normalization (possible separate PR), pdf side-exports,
the post-import metadata helper, export (`exporttree`), and the cron wrapper
(lives with the consumer dataset, not in rclone).

## Code layout and commits

- `gitannex.go`: new `case` lines, the extensions entry, the import-mode
  guard.
- `import.go`: handlers, listing, CIDs, keys, duplicates. ≲ 300 LOC.
- `extension.go`: the `selectExtension` port. ≲ 60 LOC.
- `configparse.go`: `importConfigs`.
- Tests: `import_test.go` and `extension_test.go`, in the existing `testState`
  transcript style. Fake objects wrap `fs.Object` (`Size() -1`, `ID()`,
  `Hash` → `""`). `TestEndToEndImport*` in `e2e_test.go` uses the local
  backend; tests skip based on `Features()` where needed, because cmd tests
  also run against all backends.
- Docs: `cmd/gitannex/gitannex.md` only. Do not commit
  `docs/content/commands/rclone_gitannex.md`. Comments stay terse, with no
  change narration (CONTRIBUTING.md:139, AGENTS.md:109-125).
- Commits, prefixed `gitannex:` as recent history does:
  1. `gitannex: reply UNSUPPORTED-REQUEST to unknown requests`
  2. `gitannex: add import-only tree support (importtree=yes)`: listing,
     retrieval, hash IMPORTKEY, extension, configs, docs, tests.
  3. `gitannex: import objects with unknown size or no hash as WORM keys`
  4. `gitannex: give same-named files in imported trees distinct names`

## Acceptance criteria

All must hold. `$L` is an rclone debug log, set through the environment that
git-annex passes on:
`RCLONE_LOG_LEVEL=DEBUG RCLONE_DUMP=headers RCLONE_LOG_FILE=$L`.

### A. Code quality (rclone checkout)

| #   | Command                                                                                                   | Expected                                                   |
| --- | --------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------- |
| A1  | `gofmt -l cmd/gitannex`                                                                                   | no output                                                  |
| A2  | `go build ./... && go vet ./cmd/gitannex/...`                                                             | clean                                                      |
| A3  | `golangci-lint run ./cmd/gitannex/...` (also `GOOS=windows`, `GOOS=darwin`)                               | clean                                                      |
| A4  | `bin/markdown-lint` (or `make` target) on `cmd/gitannex/gitannex.md`                                      | clean                                                      |
| A5  | `RCLONE_CONFIG=/notfound go test -count=1 -race ./cmd/gitannex/...`, with and without git-annex on `PATH` | pass                                                       |
| A6  | `go build -o $T/rclone . && PATH=$T:$PATH go test -count=1 -run TestEndToEnd -v ./cmd/gitannex/`          | pass, and `grep -c -- '--- SKIP'` = 0                      |
| A7  | `go test -coverprofile=c.out ./cmd/gitannex/ && go tool cover -func=c.out`                                | `import.go`, `extension.go` ≥ 70% (package baseline 70.0%) |
| A8  | `git diff --stat origin/master -- . ':!cmd/gitannex'`, and `go.mod` unchanged                             | empty                                                      |
| A9  | `git diff --numstat origin/master -- cmd/gitannex ':!*_test.go'`                                          | ≤ 450 added lines                                          |
| A10 | existing `gitannex_test.go` transcripts                                                                   | unmodified, except new `LISTCONFIGS` lines                 |

### B. git-annex behavior (e2e, local backend, in `go test`)

| #   | Scenario                                                              | Expected                                                                   |
| --- | --------------------------------------------------------------------- | -------------------------------------------------------------------------- |
| B1  | `initremote type=rclone` **without** importtree                       | succeeds, no panic; key/value e2e unchanged                                |
| B2  | `import --no-content` (largefiles=anything)                           | exit 0; `find .git/annex/objects -type f` empty                            |
| B3  | every imported path                                                   | `git annex lookupkey P` = `git annex calckey --backend=MD5E P` after `get` |
| B4  | `get` + `fsck --from gd`                                              | pass; a file changed behind git-annex's back → `get` fails verification    |
| B5  | re-import, nothing changed                                            | `git rev-parse gd/master` unchanged                                        |
| B6  | rename / delete / add / modify on the remote, then re-import          | tree diff exactly as expected; rename triggers 0 IMPORTKEY with I/O        |
| B7  | non-ASCII, spaces, `#`, `.hidden`, `noext`, `a.tar.gz`, `x.ab.c d.gz` | names round-trip; keys match `calckey`                                     |
| B8  | non-default `annex.maxextensionlength=5`, `annex.maxextensions=1`     | keys and suffix positions follow                                           |
| B9  | `drop` before / after `copy --to` a second directory remote           | fails / succeeds                                                           |
| B10 | clone + `verifyremote --safe` + `get`                                 | pass                                                                       |

The duplicate, WORM and unknown-size cases are unit tests with fake objects,
since the local backend has neither IDs nor duplicates.

### C. Live Google Drive (manual script, fixture below)

| #   | Check                                                                                            | Expected                                                                                                                                                                                        |
| --- | ------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| C1  | `import --no-content`, then `grep -c 'alt=media' $L`, `grep -c '/export' $L`                     | 0 and 0 (no content downloaded, no exports)                                                                                                                                                     |
| C2  | hashed paths: `lookupkey` vs `calckey` of `rclone backend copyid gdrive: <ID> $T/`               | equal                                                                                                                                                                                           |
| C3  | `git annex get -J4 . && git annex fsck --from gd`                                                | pass                                                                                                                                                                                            |
| C4  | `for i in $(seq 10); do git annex fsck --from gd talk.pptx notes.docx budget.xlsx; done`         | all pass (the WORM keys tolerate unstable exports)                                                                                                                                              |
| C5  | second import, no changes                                                                        | `gd/master` unchanged; `/export` count 0                                                                                                                                                        |
| C6  | `git ls-tree -r --name-only gd/master dups/`                                                     | `archive.tar.gz`, `archive_rclone+1gRYSx1f.tar.gz`, `diff.bin`, `diff_rclone+1Hy3YX_U.bin`, `same.bin` (once), `talk.pptx`, `talk_rclone+1OYNPD_B.pptx`; `get` of each yields the md5 of its ID |
| C7  | `sub dir/deeper/data.bin`, `linked/data-shortcut.bin`, `linked/sub dir shortcut/deeper/data.bin` | one identical key                                                                                                                                                                               |
| C8  | mutations M1–M8 (below)                                                                          | each import's `git diff --name-status gd/master@{1} gd/master` as expected                                                                                                                      |
| C9  | unexportable item (export over 10 MB, dangling shortcut)                                         | import exit 0; only that item's `get` fails, with a clear message                                                                                                                               |
| C10 | `copy --to <second remote> && drop .`, then `git annex find --not --in <second remote>`          | empty                                                                                                                                                                                           |

### Fixture

`docs/designs/annex-importtree-gdrive/gdrive-importtree-fixture.sh create|list|teardown`
(`REMOTE=gdrive`). It created `gdrive:rclone-gitannex-importtree-test`, folder
ID `1X9x8pXh1al3aOwUlZ6LOWSIZ2WvAf_g5`, on 2026-12-15.

Current contents:
- Nested dirs and unicode, space and `#` names.
- Empty, `.hidden` and `noext` files.
- Extension edge cases and an 8 MiB file.
- Native Doc, Sheet and Slides.
- `dups/` with 4 collision kinds.
- File and folder shortcuts.

Additions to make (run with `--dry-run` first where possible):
- **Names:**
  - `names/behavior .pptx` (trailing space before the extension), plus a
    native Slides named `names/behavior ` that exports onto the same name.
  - `names/a／b.txt`.
  - `.git/config`, which must be excluded from the listing.
- **Volatile sheet:** CSV `=NOW()`, imported as a Sheet. Expect
  verification-free WORM handling.
- **Export over 10 MB:** a native Slides built from a pptx with a ~15 MB
  incompressible image. C9.
- **Dangling shortcut:** create a shortcut to `tmp.bin`, then delete
  `tmp.bin`. C9.
- **Shortcut onto its target's name:** a shortcut renamed onto
  `dups/same.bin`. It collapses.
- **A real file named like a generated suffix:**
  `dups/diff_rclone+<id8 of newer diff.bin>.bin`. The id8 must be extended.

Mutations, each followed by an import and a check of the expected diff:
- M1: no change.
- M2: re-upload `notes.docx` as a Doc.
- M3: rename `README.txt`.
- M4: delete `noext`.
- M5: add a file.
- M6: delete the oldest `dups/diff.bin`. The survivor is renamed.
- M7: `updup` a file with an older `btime` into `dups/diff.bin`.
- M8: trash, then untrash.

## Open questions

- WORM for native docs (recommended) vs keeping checksum keys via a
  normalization that also canonicalizes pptx part order. The latter remains
  possible as a follow-up behind a config option.
- Upstream first or fork first: open the PR against rclone after A–C pass, or
  run from the fork (`gh-yarikoptic`) for the cron job meanwhile.
- The real target's rclone.conf: an `alias` remote over
  `gdrive,root_folder_id=1F1N…:`. Verify that alias preserves `IDer` and
  `DuplicateFiles` (it returns the wrapped Fs).
