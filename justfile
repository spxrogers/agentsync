# agentsync — task runner
#
# Run `just` (no args) to see this list. Run `just <recipe>` to invoke one.
#
# Hermeticity contract: every `test*` recipe (except `test-fast` and
# `test-live`) runs inside the container — podman-first, docker fallback.
# The repo is mounted read-only and the network is off, so a misbehaving
# test can never touch your real ~/.claude.json, ~/.config/opencode/, or
# ~/.agentsync/. `test-live` is the explicit exception: live tests need
# network access (e.g. cloning github.com/obra/superpowers) and run on
# host with their own permissive TestMain.

set shell := ["bash", "-euo", "pipefail", "-c"]
set dotenv-load := false

# Show the recipe list when invoked with no arguments.
default:
    @just --list

# Build the agentsync binary into ./bin/agentsync (host).
build:
    go build -o bin/agentsync ./cmd/agentsync

# Unit + integration tests inside the hermetic container.
test:
    ./scripts/test-in-container.sh -- go test -race -count=1 ./...

# Lifecycle e2e (build tag `e2e`) inside the hermetic container.
test-e2e:
    ./scripts/test-in-container.sh -- go test -tags=e2e -count=1 ./test/e2e/...

# Gherkin BDD suite (build tag `bdd`) inside the hermetic container.
test-bdd:
    ./scripts/test-in-container.sh -- go test -tags=bdd -count=1 ./test/bdd/...

# (entrypoint orchestrates vet → build → race tests → e2e → bdd → smoke)
# Release gate: every layer in one hermetic container run. If green, ship.
test-release:
    ./scripts/test-in-container.sh

# The same gate as a CONFIGURED machine sees it: AGENTSYNC_HOME, GROK_HOME,
# NO_COLOR and EDITOR exported into the container (fixed values — see the runner
# script). A pristine environment is also what CI looks like, so without this
# leg the suite is never exercised the way a developer who uses agentsync runs
# it (issue #270: an exported AGENTSYNC_HOME once redded out 535 tests). CI runs
# both this and `test-release`.
test-release-configured:
    AGENTSYNC_TEST_CONFIGURED_ENV=1 ./scripts/test-in-container.sh

# The packages below are the pure-unit set: zero filesystem access.
# Anything that touches the FS (even tmp dirs) is gated behind the
# container — see internal/testenv/container.go.
# Iteration only — host-safe tests (no container, no filesystem writes).
#
# `-skip` excludes the FS-touching helper tests in internal/adapter
# (TestReadFileOptional/TestReadDirOptional exercise real EISDIR/ENOTDIR errors
# via t.TempDir, so they are container-gated by testenv.RequireContainer, which
# fail-fasts on the host). Every other test in the listed packages is
# host-safe. RequireContainer stays fail-hard, so a direct
# `go test ./internal/adapter` on the host still fails loudly — and a NEW
# FS-touching test in a listed package will fail-fast here too: add it to this
# -skip list or keep it out of the host recipe.
test-fast:
    go test -race -count=1 \
        -skip 'TestReadFileOptional|TestReadDirOptional' \
        ./internal/log/... \
        ./internal/ui/... \
        ./internal/jsonkeys/... \
        ./internal/drift/... \
        ./internal/filemode/... \
        ./internal/paths/... \
        ./internal/adapter \
        ./internal/adapter/noop/... \
        ./internal/testenv/...

# Live tests fetch real upstream sources (e.g. cloning
# github.com/obra/superpowers via go-git) so they run on host with their
# own permissive TestMain. NOT part of test-release — the release gate
# stays hermetic and offline. Run this manually before any change touching
# internal/marketplace/projection or the source loader's plugin projection
# path, and as a periodic check that upstream plugin shapes haven't drifted.
# Live network-dependent tests (build tag `live`) on host. Opt-in.
test-live:
    AGENTSYNC_LIVE_PLUGIN_TEST=1 go test -tags=live -count=1 -v ./internal/marketplace/...

# Rewrites Go sources (gofmt -s + gofumpt) and go.mod/go.sum (go mod tidy) in
# place, then runs golangci-lint, pinned via `go run` (matches the version CI
# runs) so it self-bootstraps with no separate install/PATH step. `go run
# pkg@version` resolves gofumpt and golangci-lint outside the main module, so
# neither lands in go.mod — only `go mod tidy`'s deliberate edits do. CI runs
# this exact recipe and then `git diff --exit-code`, so any uncommitted
# format/tidy change fails the build — local and CI can't drift.
# The defacto entry point: format + tidy + lint, run before every commit.
lint:
    gofmt -w -s .
    go run mvdan.cc/gofumpt@v0.10.0 -w .
    go mod tidy
    go run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.12.2 run ./...

# --- Docs website (website/, Astro Starlight → agentsync.cc) ----------------
# The site reads no Go; it's a bun + Astro project. `docs-dev`/`docs-build`
# install deps on first run, and the predev/prebuild hooks regenerate the
# contract pages mirrored from docs/*.md (see website/scripts/sync-docs.mjs).

# Install the docs-site dependencies.
docs-install:
    cd website && bun install

# Serve the docs site locally with hot reload at http://localhost:4321.
docs-dev:
    cd website && { [ -d node_modules ] || bun install; } && bun run dev

# Build the production docs site into website/dist/.
docs-build:
    cd website && { [ -d node_modules ] || bun install; } && bun run build

# Preview the built docs site locally.
docs-preview:
    cd website && bun run preview

# Regenerate the contract pages mirrored from docs/*.md.
docs-sync:
    cd website && bun run sync:docs

# Publish the built docs site to the gh-pages branch — GitHub Pages "deploy from a
# branch", which costs no GitHub Actions minutes. Cleans website/dist, rebuilds,
# then force-pushes it as a single commit to origin/gh-pages. (.nojekyll + CNAME
# ship in website/public/, so the output is served as-is.)
docs-publish:
    cd website && rm -rf dist && { [ -d node_modules ] || bun install; } && bun run build
    REMOTE="$(git remote get-url origin)"; cd website/dist && git init -q && git add -A && git -c user.name="agentsync docs" -c user.email="docs@users.noreply.github.com" commit -qm "deploy agentsync.cc docs" && git push -f "$REMOTE" HEAD:gh-pages && rm -rf .git

# Full CI gate: lint + the hermetic release suite + the cross-build matrix.
# goreleaser is pinned via `go run …@version` (the same self-enforcing pattern as
# golangci-lint) so local `just ci` can't drift from the version CI/release use;
# the ci.yml version-parity guard asserts they all agree (issue #138).
# The pinned goreleaser (2.20.2) needs Go >= 1.27.4 to build, newer than go.mod's;
# with the default GOTOOLCHAIN=auto, `go run` fetches that toolchain on its own
# (GOTOOLCHAIN=local with an older go fails here).
ci: lint test-release
    # Skip sign too: the snapshot signs by default, but cosign is a release-only
    # dep (release.yml installs it); `just ci` proves the cross-build, not signing.
    go run github.com/goreleaser/goreleaser/v2@v2.20.2 release --snapshot --skip=publish,sign --clean
    just npm-smoke

# npm packaging (`npx @spxrogers/agentsync`): unit tests, then build the packages from the
# goreleaser snapshot in dist/ and install them through npx (+ bunx if present).
# Needs a snapshot first (`just ci`, or the goreleaser line above).
npm-smoke:
    node --test npm/*.test.mjs
    node npm/build.mjs --dist dist --out dist/npm
    npm/smoke.sh dist/npm

# Cut a release: validate `v`+semver, then tag & push (which fires the release workflow). Usage: `just release v0.1.0`
# No laptop? Trigger the same release from the GitHub UI/mobile app instead:
# Actions -> "release" -> "Run workflow" -> enter the version. That path validates,
# tags, and publishes in one run (see .github/workflows/release.yml).
release version:
    scripts/release-tag.sh "{{ version }}"

# Remove generated artefacts (binaries, dist, coverage reports).
clean:
    rm -rf bin/ dist/ website/dist coverage.out coverage.html
