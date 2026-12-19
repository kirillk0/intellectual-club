# Release builds

`.github/workflows/publish-intellectual-club.yml` coordinates desktop releases
and Docker images for the same commit. The old standalone image workflow has
been merged into it.

The `frontend` job runs frontend tests and builds production web assets once on
Linux. `mix assets.deploy` includes Vue type checking, Vite, Phoenix assets and
digests, and the production PWA manifest. The `web-static-<commit SHA>` artifact
contains the entire static tree, its commit SHA, and SHA-256 hashes of all files.
Consumers validate the commit and file hashes before replacing their static tree.

macOS arm64, Windows x64, and the Linux amd64/arm64 application images reuse this
artifact. Elixir dependencies, native libraries, Erlang runtimes, and Rust
binaries remain platform-specific builds with separate caches. The platform
builds can run in parallel after their prerequisites complete.

Backend tests run once on Linux and once on Windows, both including the
`:whitebox` tests that local runs skip by default. Linux runs them through
`bin/server-test --all` in parallel partitions. Windows also runs Rust
tests and portable application smoke tests. macOS runs its bundle smoke test.
The desktop GitHub release waits for both desktop builds and the Linux backend
tests; Docker builds wait for Linux backend tests. Publication is disabled for
pull requests, which still run the shared frontend, Linux backend, and Windows
checks.

Pull requests from this repository (not forks or Dependabot) additionally build
an amd64 preview app image without waiting for backend tests, rebuild the shell
outlet image only when the pull request touches its inputs, and tag both as
`pr-<number>`. The app image is labeled with the pull request number and head
SHA (`org.intellectualclub.preview.pr`, `org.intellectualclub.preview.head-sha`).
An environment started from such an image on a copy of an existing database
must run `IntellectualClub.ReleaseTasks.PreparePreviewCopy.main()` before its
first start (see the module documentation).

Pushes to `main` build desktop packages and detect changes affecting the two
Docker images. Manual runs expose `build_desktop`, `build_app`, and
`build_shell_outlet` switches. Desktop releases include seven assets: two macOS DMGs, the Windows ZIP,
three standalone Windows executables and `SHA256SUMS.txt`. Both DMGs and
the ZIP contain [IC Authenticator](../native_tools/README.md#ic-authenticator)
alongside the original `openai-oauth` CLI.

## Local builds

Req manages the application's outgoing HTTP pools. Each origin gets up to 500
HTTP/1 connections by default, shared by provider streams and other Req clients.
Set `HTTP_POOL_SIZE` to override the limit at startup; the desktop launcher sets
it to 500. Pool metrics are enabled. Custom connection timeouts retain the same
pool capacity, and requests with identical connection settings reuse a pool.
Responses WebSocket sessions use Mint directly and do not use these pools.

Local builds compile web assets themselves unless explicitly given an artifact.
Development bundles always build their own development assets.

After building production assets, export them for the current commit:

```sh
node bin/static-assets.mjs export build/ci-static "$(git rev-parse HEAD)"
```

The export directory must be empty. To reuse it on macOS:

```sh
IC_PREBUILT_STATIC_DIR="$PWD/build/ci-static" \
  ./bin/build-macos-app --mode prod --output build/release
```

On Windows, pass `-PrebuiltStaticDirectory build/ci-static` to
`bin/build-windows-release.ps1`. This skips frontend installation, tests, and
compilation, while retaining backend, Rust, and application smoke tests.

Plain `docker build .` still builds its own assets. With Buildx, an exported
artifact can be supplied as a named context:

```sh
docker buildx build \
  --build-context web-static=./build/ci-static \
  --build-arg STATIC_ASSETS=prebuilt \
  --build-arg BUILD_COMMIT_SHA="$(git rev-parse HEAD)" \
  .
```

Prebuilt mode fails for a missing, incomplete, modified, or different-commit
artifact instead of silently rebuilding assets. Artifacts belong to a single
workflow run; they are not selected from another run by a mutable branch name.

## Vendored PDF library

`server/vendor/pdf_text` is a separate, pure Elixir Mix package referenced by a
path dependency. Docker copies `server/vendor` before fetching and compiling
dependencies; `.dockerignore` excludes vendor build outputs, downloaded
dependencies, tests, and other development artifacts. macOS and Windows build
scripts run Mix directly from the checked-out `server` directory, so the same
path dependency is available without a separate copy step. Mix includes the
compiled library in each application release; no PDF NIF download is needed.

Application tests do not run dependency test suites. Whole-suite invocations of
`bin/server-test` (including CI's `--all`) run the PDF library tests once before
starting application partitions. Invocations with explicit server test paths
skip the library suite. Windows packaging runs the library suite separately
unless `-SkipTests` is set. To run only the library tests without PostgreSQL:

```sh
(cd server/vendor/pdf_text && mix test)
```

## Runtime code loading

Releases start in interactive mode (`server/rel/env.sh.eex` and `env.bat.eex`):
dependency modules are loaded on first use. Preloading all of them (embedded
mode) costs about 250 MB of resident memory, mostly for code that never runs.
Setting `RELEASE_MODE=embedded` in the environment restores preloading.

`IntellectualClub.Application` loads every application module before starting
its supervision tree, so `function_exported?/3` and `String.to_existing_atom/1`
see application modules exactly as in embedded mode. A dependency module is not
loaded until something calls it: check it with `Code.ensure_loaded?/1` before
`function_exported?/3`.
