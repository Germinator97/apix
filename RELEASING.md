# Releasing ApiX

Pre-publish checklist. **Run this every time before `dart pub publish`** — do not
publish on a green "latest" build alone.

## Why this is not just "CI is green"

- **`pubspec.lock` is not committed** (see `.gitignore`). pub.dev ignores a
  library's lock anyway, so CI resolves dependencies **fresh on every run**. A
  build that was green yesterday can be **red today with no code change**, simply
  because a dependency published a new version in between.
- ApiX declares a **wide dependency range** (`dio: ">=5.4.0 <7.0.0"`). A minor
  release of a dependency can add an enum value or change a handler signature and
  break ApiX **within its own declared range** — which every consumer would hit.
  A build that only tests the latest version does **not** prove the floor still
  works, and vice-versa.

So the release gate is: **the full check must pass on both the floor and the
latest of the dependency range** — which is exactly what the CI matrix does
(`analyze` and `test` jobs run `dio: [floor, latest]`).

## Checklist

1. **The six places a version touches.** Not four, not five — the two that get
   forgotten are at the bottom, and each was forgotten at least once.

   | # | Place | Why it is missed |
   |---|-------|------------------|
   | 1 | `pubspec.yaml` — `version:` | — |
   | 2 | `CHANGELOG.md` — a `## X.Y.Z` heading, and `## Unreleased` folded into it | Never rewrite a section already on pub.dev |
   | 3 | `README.md` — the `apix: ^X.Y.Z` install snippet | It shows the **latest** version, so it moves on patches too |
   | 4 | `doc/api/` — `dart doc .` | The number is stamped into **every** page, so a bump alone rewrites all of them |
   | 5 | `apix_example_app/` — `flutter pub get`, commit the lock | A `path:` dependency does not update the lock on its own, and only the `enforce-lockfile` CI job compares them |
   | 6 | `apix/example/` — **both** `example.dart` *and* its `README.md` | The neighbouring README describes the file; it had drifted three majors |

   Places 1–3 are guarded by `test/readme_claims_test.dart` and
   `test/changelog_defaults_test.dart`, by equality in both directions. 4–6 are
   not, and are the reason this table exists.

   For 4, the rule of thumb: a `///` doc comment or a public signature changed
   means a regen is needed; method bodies, `//` comments and `CHANGELOG.md` are
   not reflected in `doc/api/`. A version bump always is.
3. **Local verification on BOTH dependency bounds** (see commands below) — format,
   `dart analyze --fatal-infos lib test`, and `flutter test` must all pass on the
   floor **and** the latest.
4. **Push `develop` and wait for every CI job to be green.** CI runs on
   `develop` only — and once a week — never on `master`.
5. **Dry run**: `dart pub publish --dry-run` — resolve every warning.
6. **Merge into `master`, and prove it adds nothing CI has not seen**: with no
   run on `master`, its tree being develop's is the whole guarantee.
   `git diff --quiet develop master` must exit 0 **before** publishing.
7. **Push `master`, then tag it and push the tag** (`git tag vX.Y.Z`,
   `git push origin vX.Y.Z`).
8. **Publish, last**: `dart pub publish`, once `master` and the tag are pushed and
   every CI job of step 4 is green.

## Reproducing the CI matrix locally

CI pins **Flutter 3.24.0** for `format`, **3.44.0** for `test` — the package's
floor, sentry_flutter 10's — and uses the **latest stable** for `analyze`.
Mirror them with FVM: `3.24.5` (≈ CI format), `3.44.0` (≈ CI test) and a recent
stable (e.g. `3.50.x`, ≈ CI analyze). Replace `<flutter>` with the version under
test.

⚠️ A fresh resolution means **no lock**. `pub get` never moves a locked version
that still satisfies the constraint, so a lock left by an earlier run keeps the
old major under a new SDK — and the run passes, measuring nothing new. Remove
`pubspec.lock` first, and read the resolved version before trusting a green
run.

```bash
# --- LATEST of the dio range (fresh resolution, like CI with no lock) ---
rm -f pubspec.lock
<flutter> pub get                 # or: pub upgrade dio, to force the newest
dart format --set-exit-if-changed lib test
dart analyze --fatal-infos lib test
flutter test

# --- FLOOR of the dio range (what CI's `dio: floor` cell does) ---
<flutter> pub get
<flutter> pub downgrade dio       # pins dio to 5.4.0, keeps the rest resolvable
dart analyze --fatal-infos lib test
flutter test

# --- The plugin ranges (plugin-floor / plugin-latest) ---
rm -f pubspec.lock
<recent stable> pub get           # 11.x resolves from Flutter 3.38 only
grep -A7 '^  flutter_secure_storage:$' pubspec.lock | grep version
flutter test
# both floors at once, as plugin-floor does: 10.0.0 and 10.4.0
<flutter> pub downgrade flutter_secure_storage sentry_flutter
flutter test
```

The `device-probes` job runs the demo app's `integration_test/` on an API 30
emulator at both plugin bounds. Locally, in `apix_example_app`, after resolving
the bound the same way: `flutter test integration_test -d <serial>
--dart-define=SENTRY_DSN=<dsn>` — with Sentry active, like every run of the
demo.

Run the `analyze` step on the recent stable too — a newer analyzer surfaces lints
the pinned 3.44.x does not, as `unreachable_switch_default` once did for the
old 3.24 pin.

## Recurring gotchas

- **External enum evolution.** When a dependency's enum (e.g. `DioExceptionType`)
  gains a value in a newer release, a `switch` over it cannot name the new value
  (absent from the floor) nor omit it (non-exhaustive on the latest). Use a
  reachable `default:` and drop the redundant named cases so it stays exhaustive
  **and** reachable on both bounds.
- **Handler signature drift.** Interceptor handler overrides in tests
  (`ErrorInterceptorHandler.reject`, etc.) must match the signature across the
  whole range; adding an optional parameter is a valid override on both old and
  new versions.
- **Do not commit `pubspec.lock`.** Pinning it would make CI deterministic but
  would **hide** exactly the range drift this flow is meant to catch.
