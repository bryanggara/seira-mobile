# Device QA for seira-mobile (fork only)

Maestro flows run on an Android emulator in GitHub Actions, against a
disposable Seira server built from `seira-bot/seira` source. The server uses
the repository's fake engine: no model key, no real account and no real data.

This folder and `.github/workflows/qa-maestro.yml` live only on the
`qa/maestro` branch of `bryanggara/seira-mobile`. They are never part of a
pull request to `seira-bot/seira-mobile`. Fix branches are cut from
`upstream/main`, so they never contain these files.

## What one run does

1. Checks out the app (`MOBILE_REPO@MOBILE_REF`) and the server
   (`seira-bot/seira@SERVER_REF`), and records both commits in the run summary.
2. Boots an API 35 x86_64 emulator (KVM) while it builds the debug app.
3. Starts the server with `scripts/control-seira.ts launch`. Its one bot is
   named `Fixture Starter`.
4. Pairs the app twice, each time from a cleared app:
   - **client**: a code minted with `{"scopes":["client"]}` (chat only);
   - **admin**: a code minted with `{"scopes":["admin","client"]}`.

   The code comes from `POST /api/auth/pairing` on the runner's loopback (the
   owner on a headless server). `harness/pair-android.yaml` types
   `10.0.2.2:PORT` and the code into the app's own "Or enter the address"
   form. The harness lists the session ids from `GET /api/auth/sessions`
   before each pairing; afterwards exactly one new id must appear, with
   exactly those scopes, or the scenarios for that session do not run.
5. For each scenario in `SCENARIOS`, runs `flows/<scenario>-client.yaml` on
   the client pairing and `flows/<scenario>-admin.yaml` on the admin pairing.

The job fails if any pairing or flow fails. A **client flow that passes**
shows the behaviour it describes, which is how a bug counts as reproduced.

## Start a run

Edit `run.env`, then commit and push to `qa/maestro`:

```ini
SCENARIOS=activity send-image
MOBILE_REPO=seira-bot/seira-mobile
MOBILE_REF=main
SERVER_REF=main
```

To check a fix before and after, run once with `MOBILE_REF=main` and once with
`MOBILE_REPO=bryanggara/seira-mobile` and the fix branch as `MOBILE_REF`.

GitHub starts `workflow_dispatch` only for workflows on the default branch, so
the Run workflow button does not appear while this file is only on
`qa/maestro`. A push is the trigger.

## Read the result

The run summary has the app and server commits and a table of each session,
scenario and result. The `qa-android-<run id>-<attempt>` artifact (kept 14
days) holds:

| Path | Contents |
| --- | --- |
| `summary.md`, `results.tsv` | The same table |
| `runs/<session>/pair/` | The pairing: screenshots, `sessions-before.json` (ids before pairing), `session.json` (id, label, scopes, createdAt of the new session) |
| `runs/<session>/<scenario>/` | Maestro screenshots, `screen.mp4`, `logcat.txt`, `maestro.log`, `report.xml`, `debug/` |
| `server/` | `launch.json`, `server.log`, `bots.json` |
| `emulator.log`, `install.log` | Device setup |
| `avd-env.txt`, `avdmanager-*.{log,txt}`, `emulator-list-avds.txt`, `avd-config.ini` | Where the AVD was created and its final `config.ini` (written even when the emulator step fails) |

The artifact holds only fixture data. Anyone signed in to GitHub can download
artifacts of a public repository.

## Notes

- One run takes the emulator boot (a few minutes), the Gradle build and about
  one to three minutes per flow.
- Maestro is pinned to a version and checked against its SHA-256 in the
  workflow.
- The other workflows of this repository do not run on a push to
  `qa/maestro`.
- iOS (macOS runner and simulator) is not in this workflow yet.
