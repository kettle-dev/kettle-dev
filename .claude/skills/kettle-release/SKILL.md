---
name: kettle-release
description: Prepare a RubyGem release in the kettle-dev family (kettle-dev, kettle-test, kettle-jem, kettle-changelog, and other StructuredMerge/kettle-jem managed gems). Use when asked to bump a version, cut, prepare, or ship a release, or to recover a failed `kettle-release` run. Covers version bump, changelog, tests/lint, pre-release gates, checksums, and the `kettle-release` command, with mandatory stop-and-ask before anything is pushed, tagged, or published.
---

# kettle-release: preparing a kettle-dev family gem release

Canonical flow (README "Releasing (maintainers)", CONTRIBUTING "To release a new version"):

```console
bin/kettle-pre-release   # readiness gates
bin/kettle-changelog     # Unreleased -> versioned section
bin/kettle-release       # everything else, incl. push/publish
```

Family-wide releases use the separate `kettle-family` gem, which shells out to
`kettle-release` per member. For a family release, prepare each member as below,
then hand off to the user.

## Hard rules

- **Never push, tag, publish, or create a GitHub Release without explicit user approval in this conversation.** That covers `git push`, `git tag`, `bundle exec rake release`, `gem push`, `kettle-gh-release`, `kettle-family` publish, and **`kettle-release` itself**: from step 9 on it pushes to every remote, then publishes to RubyGems.
- Never pass `--yes` to `kettle-release` unless the user asks for it.
- Never hand-edit `CHANGELOG.md`. Use `kettle-changelog` (see below).
- Don't release when `## [Unreleased]` in `CHANGELOG.md` is empty. Stop and tell the user.
- Run commands as `mise exec -C <project> -- …`. If mise hangs after editing `mise.toml` or `.env.local`, run `mise trust -C <project>`.
- Never set `BUNDLE_GEMFILE`/`BUNDLE_LOCKFILE` by hand for release work. `kettle-release` selects the lockfile for each phase.
- Gem signing passphrase and RubyGems MFA OTP belong to the user. Never ask for them in chat.

## 1. Orient

```bash
git status && git log --oneline -5
grep -rn "VERSION =" lib --include=version.rb
sed -n '/## \[Unreleased\]/,/## \[/p' CHANGELOG.md
ls checksums | sort -V | tail -2      # last released version
```

- The tree must be clean. Work on the trunk (`main`) or on the release branch the user names.
- Check that every user-facing change since the last tag has an Unreleased entry. To add a missing one:
  `bundle exec kettle-changelog --add-unreleased-entry --section Fixed --entry "…"`
  Sections: Added, Changed, Deprecated, Removed, Fixed, Security.

## 2. Version bump

Pick the SemVer level from the Unreleased entries. Breaking changes, including
dropped Ruby/engine support, are major. New features are minor. Fixes only are
patch. Ask the user if it's unclear.

```bash
bundle exec kettle-bump patch --dry-run   # preview: major|minor|patch|pre|X.Y.Z
bundle exec kettle-bump patch             # writes lib/**/version.rb (+ literal gemspec version)
git commit -am "🔖 Bump gem version"      # house convention: version.rb only
```

Skip this if `version.rb` already holds the unreleased target version (it's
newer than the latest `checksums/*.gem.sha256`).

## 3. Local quality gates (read-only, safe)

```bash
mise exec -C . -- bin/setup
mise exec -C . -- bundle exec kettle-test             # full suite + coverage gate; never pipe through head/tail
mise exec -C . -- bundle exec rubocop-gradual
mise exec -C . -- bundle exec rake reek
mise exec -C . -- bin/kettle-pre-release              # GHA SHA pins, Markdown refs/images; resume with -cN
mise exec -C . -- bundle exec kettle-reset --check Gemfile.lock   # no local paths/checksum gaps
```

- Stale action pins: `kettle-gha-sha-pins --write --upgrade patch`, then commit.
- Fix failures and commit them separately before moving on. Don't skip gates.
- Remote CI: check that the latest trunk run is green (`gh run list --branch main --limit 10`).
  It's normal for `kettle-release` step 10 to wait on CI again later.

## 4. Changelog section (optional dry-run)

`kettle-release` step 0 runs `kettle-pre-release` and then `kettle-changelog`. That
turns `[Unreleased]` into `[X.Y.Z] - YYYY-MM-DD`, adds coverage/doc stats, and
updates compare links. Only run it on its own if the user wants to review the
section first. It needs `coverage/coverage.json` from the `kettle-test` run.
After that, `kettle-release` must run with `--skip-changelog`.

## 5. STOP: hand off before release

Summarize for the user, then **ask before going further**:

- Version: old → new, and why that SemVer level.
- Unreleased entries that will ship.
- Gate results (tests, coverage, lint, pre-release, lockfile check, CI status).
- The exact command, for example:

```bash
mise exec -C . -- bundle exec kettle-release
# with 1Password secrets:  … kettle-release --secrets-provider 1password
# check secrets first:     bundle exec kettle-release-secrets-doctor
```

What `kettle-release` does (steps 0–19):
0 pre-release + changelog · 1 Bundler ≥ 2.7 lockfile update commit · 2 version/RubyGems
sanity, badges · 3 `bin/setup` · 4 `bin/rake` · 5 appraisals + `bin/rake yard` ·
6 commit `chore(release): 🔖 prepare release vX.Y.Z` · 7 optional `act` (`K_RELEASE_LOCAL_CI`) ·
8 trunk sync · **9 push** · 10 CI monitor · **11 merge to trunk + push** · 12 pull trunk ·
13 signing checks · 14 `rake build` · **15 `rake release` (RubyGems, needs OTP)** ·
16 `bin/gem_checksums` → `checksums/<gem>-X.Y.Z.gem.sha256/.sha512` commit ·
**17 push checksums** · **18 GitHub Release (`GITHUB_TOKEN`)** · **19 push tags**.

It prompts for the signing passphrase and the MFA OTP on a TTY. The user should
usually run it in their own terminal. Run it yourself only if the user says to
and a secrets provider (1Password) is set up.

## 6. Recovery (after approval only)

- Transient CI/provider failure, same commit: `kettle-release --start-step 10` (CI) or `--start-step 15` (publish).
- Code, version, changelog, or lockfile changed: rerun from step 0.
- Pre-release gate deliberately handled: `--start-step 1`.
- Appraisal-only breakage: `--skip-appraisals`. Long CI: `--ci-time-limit 600 --ci-required-workflows current,locked_deps`.
- `--skip-ci` skips CI monitoring. It doesn't mean CI passed. Say so if you use it.
- Lockfile has local paths or checksum gaps: `bundle exec kettle-reset release-lockfiles`.
- Checksums after a manual publish: `bin/gem_checksums`. It commits but doesn't push. Compare with `sha256sum pkg/<gem>-X.Y.Z.gem`.

## Local install without releasing

```bash
SKIP_GEM_SIGNING=true gem build *.gemspec && gem install --force *.gem
```
