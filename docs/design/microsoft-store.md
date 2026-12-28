# The Microsoft Store — flights first, everyone second

Status: **decided**, 28 December 2026. Steps 1 to 4 of §8 are built: the package
reader and its cross-check, the credential, the reads, the upload to a flight,
and `submit`. One package was uploaded to a flight and published to it. Nothing
has been submitted to the public yet.

AuthPass is in the Microsoft Store. CI builds its `.msix`, and a person uploads
it in Partner Center. This proposes `cux_ship microsoft`, so that a build goes
to a test group by command and to everyone by a second, separate command.

It is written from Microsoft's documentation and the source of Microsoft's own
CLI. **The reads, one upload to a flight and a dry run of `submit` were tried
against an account**, on 28 December 2026.
Where the documentation is silent the text says *unmeasured*, and §9 collects those.

## The decisions

Herbert accepted all five on 28 December 2026.

| | Question | Decided | |
|---|---|---|---|
| **1** | What is the package version of a build? | `major.minor.<build number>.0`, so 2.0.1 build 2196 is `2.0.2196.0` | §3 |
| **2** | What is the public command called? | `microsoft submit`, taking the file again. Not `promote` | §1 |
| **3** | A new build arrives while the last one is in certification | Refuse with its own exit code, and never cancel what is in review | §4 |
| **4** | When does the train count a flight as holding a build? | Once Microsoft has accepted it for certification, not once testers have it | §6 |
| **5** | Where does the upload run? | In a job of its own on Linux, not in the Windows build job | §5 |

## 1. The commands

```bash
cux_ship microsoft upload --manifest dist/authpass.msix.manifest.json   # → the flight
cux_ship microsoft status                                               # public, and each flight
cux_ship microsoft build-number --submitted                             # one number, for scripts
cux_ship microsoft submit --manifest dist/authpass.msix.manifest.json   # → everyone
cux_ship microsoft rollout --to 0.5 | --finalize | --halt               # later
```

- **`upload`** puts one package in a *package flight*, which is a named group of
  testers. It has no flag that reaches the public. `--flight` names the group,
  defaulting to the configured one, and there is no default beyond that.
- **`status`** prints what is live, what is in certification and what was
  rejected, with Microsoft's reasons and the link to the certification report.
- **`build-number`** is the counterpart of `play version-code`. It reads the
  configured flight, or everyone with `--public`.
- **`submit`** sends a package to everyone. `--rollout 0.1` starts at 10% of
  existing users, with the same flag and the same fraction as Play's.

`upload` and `submit` ask first, and refuse without a terminal or `--yes`, as
every store write here does. `--dry-run` performs the reads and every check and
writes nothing. Like the App Store and unlike Play, there is no transaction to
rehearse: creating a submission is already a write.

**Decision 2: `submit` rather than `promote`.** `promote` means publishing bits
the store already holds, and cannot be given an artifact. Partner Center can do
that, copying a flight's packages into a public submission. The API documents no
equivalent, so the file has to be sent again. A command called `promote` that
uploads a file would break the promise the word makes for the other stores.

The API reports a package's version and not its digest, so `submit` cannot prove
that its file is the one testers ran. It verifies the file against its manifest,
and **refuses unless the flight holds that same version**, with `--untested` to
say otherwise. A line in the confirmation would not be enough: under `--yes`
nobody reads it.

A flight names only what it holds now, so a tested build that a newer one has
replaced is refused too. Then `--untested` is the way, and says more than it
means.

A rebuild of the same commit under the same number still passes. The `sha256` in
the `uploaded/` tag cannot close that, because one tag serves every store and
names the bytes of whichever uploaded first, which may be the Android bundle
(`upload-record-scope.md`). What closes it in practice is submitting the file and
manifest CI uploaded, not a fresh build.

Two values have to be declared, because nothing in a Flutter project carries
them:

```yaml
# .cux-ship.yaml
microsoft:
  app-id: 9XXXXXXXXXXX     # the Store ID
  flight: Testers          # the default for --flight
```

## 2. Calling the API directly

**Recommended over wrapping `msstore`.** That CLI needs the .NET 9 runtime and
describes itself as a preview. It stores credentials through a `reconfigure`
step that takes the secret on the command line. Its `publish` also deletes a
pending draft without asking, which is the behavior §4 refuses. The API is small:
JSON over HTTPS and one file upload.

One flight upload is these calls, all below
`https://manage.devcenter.microsoft.com/v1.0/my/applications/{app-id}`:

| | Call | |
|---|---|---|
| 1 | `POST login.microsoftonline.com/{tenant}/oauth2/token` | client credentials; the token lasts 60 minutes |
| 2 | `GET` the app, then `/listflights` | identity, publisher, pending and published submissions |
| 3 | `POST /flights/{id}/submissions` | a draft, copied from the last published one |
| 4 | `PUT /flights/{id}/submissions/{sid}` | the package list, with the new file as `PendingUpload` |
| 5 | `PUT` to the draft's `fileUploadUrl` | a **ZIP containing** the `.msix`, sent to Azure Blob Storage |
| 6 | `POST …/{sid}/commit` | |
| 7 | `GET …/{sid}/status` | until it leaves `CommitStarted` |

`submit` is the same without `/flights/{id}`. What the pages make easy to miss:

- **The upload URL is itself a credential.** It is a signed address (SAS) that
  allows writing without a token, so it must never be printed. It is in every
  submission the API returns, not only in HTTP errors that quote their address,
  so the client takes it out of the document as it arrives and nothing that
  prints ever holds it. Microsoft's CLI also rewrites a literal `+` in it to
  `%2B`.
- **Creating and committing are not safe to repeat.** After a lost response the
  submission is read again before anything is retried. The token may also expire
  during a slow upload, so a 401 fetches a new one once, and the poll in row 7
  has a deadline.
- **Send it in 4 MiB blocks.** The documented URL carries storage version
  2014-02-14, which caps a single write at 64 MiB. Blocks work under every
  version, and give real progress for `--json`.
- **`PendingCommit` after `CommitStarted` is a failure.** Microsoft's PowerShell
  module treats it as one the server will not recover from. Waiting for a
  `*Failed` status alone would wait forever.
- **The draft is a copy, so everything in it is inherited**: old packages,
  publish mode, rollout. The new package replaces those of the same architecture
  and leaves others. Publish mode is set to `Immediate` explicitly, since the API
  documents no "publish now" for a manual one.
- **A public submission's `PUT` replaces the whole document**, listing and price
  included. It is edited as raw JSON and sent back, so a field this tool has
  never heard of survives.
- **Price is a guard, not a feature.** If the API returns a price it would not
  accept back, `submit` refuses. Microsoft's CLI does the same, because
  submitting it could reset a paid app to free.

`submit` also writes *What's new* from the changelog, for each language the
listing already has (the limit is 1500 characters). Otherwise the copied draft
would republish the previous release's text. The rest of the listing is out of
scope. Microsoft writes the languages in lower case, so `CHANGELOG.de-DE.md` is
matched to `de-de` without regard to it.

**The first public submission is made in Partner Center.** There is nothing to
copy the listing, the price and the age ratings from, so `submit` refuses.

The API answers 409 for an app that uses mandatory updates, and that is reported
as what it is. The CLI's limit to free products is not one we inherit, but only a
free app will have been tried.

The ZIP needs `package:archive`, which the reader in §3 already uses.

## 3. Reading the package, and its version

`baked_facts.dart` trusted `msix` because it had no reader. The new one reads the
`Identity` element: name, publisher, version and architecture. In an `.msix` that
is `AppxManifest.xml`; in an `.msixbundle` it is
`AppxMetadata/AppxBundleManifest.xml`, which lists each inner package with its
own architecture. For a bundle it is the applications inside that are compared
with the manifest, and they have to agree with each other. The bundle's own
version cannot be required to match: `makeappx bundle` uses the current date and
time when it is given none. The Store goes by that one, though, so `upload` and
`submit` need both to be the build's.

It uses `package:archive` and not `unzip`, which the `.aab`, `.apk` and `.ipa`
readers spawn. This format is built on Windows, where `unzip` is not part of the
system, and a reader that cannot run refuses: spawning would have broken
`manifest write` on the machine that builds the package. `image` already brings
`archive` in, so a consumer gains no package, though one locked to an `image`
before 4.5.2 moves from archive 3 to 4.

**What Microsoft requires of a version:**

- Four numbers, each up to 65535. The first cannot be 0.
- **The fourth must be 0.** It is reserved for the Store, which may change it, so
  only the first three are compared.
- Two packages with the same version cannot have the same architecture.
- **A new submission does not need a higher version.** Packages may be submitted
  in any order, and each device gets the highest one it qualifies for. A lower
  version is therefore accepted, certified, and never delivered as an update.

**Decision 1: `major.minor.<build number>.0`.** AuthPass sends `2.0.0.0` for
every build of 2.0.0, so testers would never be offered the second one. The
fourth number is taken, so the build number has to go in one of the first three.

| Scheme | 2.0.1 build 2196 | |
|---|---|---|
| **`major.minor.build.0`** | `2.0.2196.0` | **recommended.** Readable, always increases, and the build number can be read back. Windows shows no patch number |
| `major.(minor×100+patch).build.0` | `2.1.2196.0` | keeps the patch, but looks like 2.1 |
| `major.minor.(patch×1000+n).0` | `2.0.1196.0` | needs a second counter, and overflows at patch 65 |

Reading the build number back is what decides it. It lets the cross-check
compare the artifact with its manifest, and `build-number` answer from the store
alone. The scheme holds until build 65535. **It is one-way:** after `2.0.2196.0`,
a plain `2.0.1.0` is a lower version and reaches nobody who has the newer one.

`cux_ship microsoft package-version` prints it, offline, for the build to pass to
the packager. That way the build and the check share one definition.

**What each command does with the version it finds:**

| Package version | `manifest write` | `upload`, `submit` |
|---|---|---|
| `2.0.2196.0`, matching | checked; the patch is taken on trust | accepted |
| `2.0.1.0`, today's form | written, saying it carries no build number | refused |
| anything else | refused: not the build the manifest describes | refused |

The middle row keeps AuthPass's current Windows build working when it takes the
new `cux_ship`, before its workflow changes.

**Refused before anything is sent:** a fourth number that is not 0; a number out
of range; a name or publisher that differs from the app's; and a version not
above what that audience already has. Only some of these are the Store's own
refusals. The last is ours, since the Store would take the package and testers
would see nothing.

**A build the flight already holds is success, not an error**, as `play upload`
has it: re-running a job must be safe. This is only sound because the version
carries the build number.

## 4. A submission already under way

An app has one pending public submission, and each flight has one of its own.
**A flight goes through certification too, which can take up to three business
days**, so a team that pushes often will meet its own previous build.

| What is pending | `upload` and `submit` |
|---|---|
| nothing | create one |
| this same build, accepted: `PreProcessing` or later | report it and exit 0 |
| this same build, in `CommitStarted` | go on polling it |
| another build, in certification or publishing | refuse, exit **7** |
| a draft nobody committed, or a failed one, **whatever build it names** | refuse and describe it, exit 1; `--replace-pending` replaces it |
| a draft that lists no package at all | replace it |
| a draft made in Partner Center | refuse and say what to do there, exit 1, whatever the flags |
| a state this tool does not know | refuse and describe it, exit 1, whatever the flags |

**Replacing means deleting it and creating one, except on a flight that has never
published anything.** Such a flight exists only as long as its first submission.
Deleting that one deletes the flight, through the API as in Partner Center, and
the create that follows is answered 404. So there the submission is filled in:
its packages are dropped and the new one is added. For the same reason a run that
fails there keeps the draft.

**Every new flight comes with an empty draft, and who made the flight decides
whether it can be used.** The API may neither change nor delete a submission made
in Partner Center (400), and one made there has no `fileUploadUrl`, which is how
it is recognized before anything is recorded. With a flight made there, the first
package has to be submitted there too. With one made by the API
(`POST /flights`), the first upload can come from here.

**"This same build" is asked without the fourth number**, which the Store may
change. A package whose version Microsoft has not read yet is recognized by its
file name, which is why the upload names it after its version. When that is read
is unmeasured. A submission about to be deleted is read once more after the
confirmation, and one that changed by then is left alone.

What is *published* is asked first: this same build exits 0, and a higher one
for the same processor is a refusal, since nobody would be offered the lower.

**The state is asked before the build.** A run killed between adding its package
and committing leaves a draft that names this very build. Matching on the build
first would report success for a package nobody was ever sent.

**Decision 3: refuse, with exit code 7.** A CI job can then treat "the Store is
busy" as a skipped upload and still fail on everything else. The cost is that the
skipped build never reaches testers; the next push does. The alternative, always
replacing, risks never finishing a certification on a busy branch. Whether the
API would allow deleting a submission in review is unmeasured in any case.

Skipping is for ordinary pushes. **A release has to fail on 7**: the train's
`internal` row waits for exactly the release's build, so a skipped one would
stay `pending` for good.

A run that fails before its commit deletes the draft it created, except on a new
flight as above. It never deletes
one it did not create unless told to, because that may be somebody's work in
Partner Center.

**A canceled CI job cannot clean up after itself**, and its draft then stops every
later upload until a person passes `--replace-pending`. Passing that flag always
is not the way out, since a second run would delete the first one's draft in the
middle of its upload. The workflow needs a `concurrency` group without
`cancel-in-progress`, and the refusal names the draft's version, so whoever reads
it can tell a leftover from somebody's work.

Two more rules of Microsoft's that the errors should explain:

- A submission made by the API and then edited in Partner Center can no longer be
  committed by the API. It has to be deleted.
- A rollout has to be finalized or halted before the next submission, and 100% is
  not finalized.

## 5. Credentials

One new entry in the encrypted secrets file:

```yaml
microsoft:
  store_api:
    tenant_id: …
    client_id: …
    client_secret: …
```

`secrets exec --only microsoft.store_api` gives it to the step that needs it and
to no other. The two ids travel as `MICROSOFT_STORE_TENANT_ID` and
`MICROSOFT_STORE_CLIENT_ID`. The secret is written to a private file, with only
`MICROSOFT_STORE_CLIENT_SECRET_PATH` in the environment, for the reason the Play
key is: a build that echoes its environment has already leaked a key once.

- **No seller id.** `msstore` asks for one; the submission API does not use it.
- The guard that keeps secrets out of cleartext fields recognizes `base64`,
  `password` and `value`. It had to learn `client_secret`, or it would guard
  nothing here.
- `secrets check` can only report this credential as `opaque`, since testing it
  needs the network. `microsoft status` is the real test.

**What Herbert sets up, once:**

1. In Partner Center → Account settings → Tenants, link an Entra ID tenant, or
   create one there at no charge.
2. In User management → Microsoft Entra applications, create an application and
   give it the **Developer** role. Microsoft documents Manager, which can also
   change users, roles and tenants. Developer is enough for the reads, for
   creating a flight, and for uploading to one and committing. This needs an account that is Manager in Partner
   Center and global administrator in the tenant.
3. Add a key. It is shown once, and **it expires**; the date is on that page.
4. Create a tester group and a package flight using it. A flight made in Partner
   Center needs its first package submitted there (§4).
5. Check that the app does not use mandatory updates.
6. Put the three values into the secrets file with `cux_ship secrets add`.

**That key reaches every app in the account, not only AuthPass.** An alternative without a stored secret exists:
GitHub's own identity can be exchanged for a token. It would not work from a
laptop, so it is a later addition and not the start.

**Decision 5: upload from a separate Linux job.** The Windows job builds and
hands over the `.msix` with its manifest; a small job uploads it. The credential
is then never present where the build's dependencies run. It also avoids a known
fault: under `secrets exec` on Windows, a Dart process started below the child
can die silently (CHANGELOG, *Known limitation on Windows*).

## 6. Provenance, events and the train

**The tag is the existing one.** `upload` and `submit` both send an artifact, so
both record `uploaded/v2.0.1+2196` under the same setting, with the same
collision refusal and exit 3. A second store finding the tag already there is
ordinary (`upload-record-scope.md`).

**One difference in order.** The other stores write the tag before any contact.
Here the reads come first and the tag is written immediately before the first
write. "The Store is busy" will be common, and it would otherwise leave a tag for
an upload that was never attempted. So `uploadRecordFor` answers for `submit` as
well as `upload`, and the command is handed a callback to record with.

**Events.** `upload --json` streams a new kind, `microsoft.upload`, with the
states `documents.dart` already has. Blocks give it byte progress, like Play. It
ends when Microsoft accepts the package. Certification is days, not a wait to
hold a job open for. `status --json` is `microsoft.status`; it carries our
closed list of states with Microsoft's own word beside it, as
`processingStateRaw` does for Apple.

**The train.** AuthPass's row could become:

```yaml
microsoft:
  read: "tool/ship.sh microsoft build-number --submitted"
  internal: {kind: wait}
  production: {kind: run, command: "tool/submit-microsoft.sh {version} {build}"}
```

`production` is a script and not `kind: ship`, because `submit` needs the file
and a train step can name only `version`, `build`, `destination` and `stage`. The
`.msix` is on AuthPass's artifact server, so the script fetches it with its
manifest and then calls `submit --manifest`.

**Decision 4: count a build once it is accepted.** Without `--submitted`,
`build-number` prints what testers can install. `internal` waits an hour by
default and certification can take days, so that reading would leave the row
`pending` on nearly every release. With `--submitted` it also counts a build
Microsoft has accepted and not rejected. The cost is that `observed` then means
*handed over*, not *installable*; `status` says which.

`submit` finishing means *in certification*, not *public*. The train records it
the way it records an App Store promotion.

## 7. Tests, and the first real upload

No test needs an account. A fake API server in the suite carries what the tested
branches select on: one pending submission at a time, a draft that is a copy of
the last published one, a commit that ends in `CommitFailed` when the ZIP lacks a
listed file, and a status that moves. Failures are injected separately for the token, the
block upload, the commit and the poll. Each guard is watched failing with the
guard removed.

The reader gets small packages built in the test, and is run once by hand
against a real AuthPass `.msix` before it is trusted.

**The first contact, in order, each step stopping if it surprises:**

1. `microsoft status`. It only reads, and proves the credential.
2. `microsoft upload --dry-run` with a real package.
3. `microsoft upload` to a flight whose only member is Herbert. The public
   version is untouched, and flight members are the only people who can get it.
4. Install it from the Store on a Windows 11 machine and test the passkey
   provider (authpass/authpass#751). A flight is the right place for that, since
   the package is signed by the Store and has its real identity.
5. Upload a second build of the same version, and see Windows offer it. This is
   what tests decision 1.

`submit` waits until all five have worked. **A flight passing certification does
not prove the public submission will:** some check failures are only notes for a
flight and have to be fixed for a release.

One thing to tell testers: members of a flight get *only* the flight's packages,
even when the public version is newer. The flight has to keep receiving builds.

## 8. Building it

Each is one pull request, and each is useful if the next never happens.

1. **The reader and the version**: `.msix` and `.msixbundle` in `baked_facts`,
   the cross-check, `microsoft package-version`. Offline. **Built.**
2. **The credential and the reads**: the schema entry, `--only`, `secrets add`
   and `check`; then the client with token, retries and redaction, `status` and
   `build-number`. One step, because a credential nothing reads cannot be tried.
   **Built**, and `status` run against the account.
3. **`microsoft upload`**: flights, §4's table, the tag, and exit code 7.
   **Built**, and the first package was accepted on 2026-12-28.
4. **`microsoft submit`**, with *What's new* and the price guard. **Built**, and
   a dry run against the account works. §7 says what comes before a real one.
5. **Rollouts**: `submit --rollout` together with `microsoft rollout`. Not
   earlier, because a rollout nobody can finalize blocks the next release.
6. **`--json`** for `status` and `upload`.

AuthPass changes in its own repository: the package version and the upload job
after 3, the train's row after 4. The version waits for 3 because it is the
one-way part, and §7's fifth check is what shows that it works.

## 9. Open: what only an account can answer

Status: **open**.

- **Does the API take a file again that a flight already has?** Partner Center
  does: on 2026-12-28 the very file that was live in a flight was uploaded to a
  public draft and came out as validated, and the draft was deleted unsent. So
  `submit` has the right shape. The API reads a package only after the commit, so
  the first public release is what shows it there. The one refusal seen is of the
  same package twice in one submission.
- **Can a first submission that failed be filled in again?** §4 tries it with
  `--replace-pending`, since deleting it would delete the flight.
- **What does the API call the architecture of a bundle?** Undocumented, so a
  bundle always replaces a bundle.
- **Can a submission in certification be deleted by the API?** Decision 3 does
  not depend on it.
- **How long does certification of a flight take in practice?** The documented
  figure is "up to three business days". The first build took two hours at most.
- **Is the Developer role enough to submit to the public?** It is for a flight.

## Sources

Read on 28 December 2026:

- [Create and manage submissions](https://learn.microsoft.com/en-us/windows/uwp/monetize/create-and-manage-submissions-using-windows-store-services),
  [app submissions](https://learn.microsoft.com/en-us/windows/uwp/monetize/manage-app-submissions),
  [flight submissions](https://learn.microsoft.com/en-us/windows/uwp/monetize/manage-flight-submissions)
- [Package requirements and version numbering](https://learn.microsoft.com/en-us/windows/apps/publish/publish-your-app/msix/app-package-requirements),
  [package flights](https://learn.microsoft.com/en-us/windows/apps/publish/package-flights),
  [gradual rollout](https://learn.microsoft.com/en-us/windows/apps/publish/gradual-package-rollout),
  [certification](https://learn.microsoft.com/en-us/windows/apps/publish/publish-your-app/msix/app-certification-process)
- [Entra applications in Partner Center](https://learn.microsoft.com/en-us/windows/apps/publish/partner-center/manage-azure-ad-applications-in-partner-center),
  [Put Blob limits](https://learn.microsoft.com/en-us/rest/api/storageservices/put-blob)
- [`msstore` commands](https://learn.microsoft.com/en-us/windows/apps/publish/msstore-dev-cli/commands),
  [its source](https://github.com/microsoft/msstore-cli),
  [StoreBroker](https://github.com/microsoft/StoreBroker)
