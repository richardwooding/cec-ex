# Releasing

A release has two halves. The precompiled NIFs are built by CI and attached
to the GitHub release; the Hex package, which carries a checksum file for
those NIFs, is published afterwards. `mix compile` in a user's project
downloads the NIF for its platform from the GitHub release named by the
version (`base_url` in `lib/cec_playback/native.ex`) and refuses it unless
its SHA-256 is in that checksum file, so the checksum file can only be made
once the NIFs exist, and the package is useless without it.

## One-time setup

- **GitHub:** the repository `richardwooding/cec-ex` (the URL is built into
  `lib/cec_playback/native.ex`, `mix.exs` and the README badges). The
  `release` workflow needs no secrets: it uses the job's `GITHUB_TOKEN`
  with `contents: write`. If the repository restricts the default token
  to read-only, the `permissions:` block in the workflow overrides that.
- **Hex:** an account on hex.pm (`mix hex.user register`, or sign up on the
  website), with two-factor authentication enabled
  (hex.pm/dashboard/security). Authenticate this machine with
  `mix hex.user auth`. The package name `cec_playback` must be free.

## Each release

1. Update the version in `mix.exs` (`@version`) and
   `native/cec_playback_nif/Cargo.toml`, move the `[Unreleased]` notes in
   `CHANGELOG.md` under the new version, and commit.

2. Tag and push:

   ```sh
   git tag v0.1.0
   git push origin main v0.1.0
   ```

   The `release` workflow checks that the tag matches `@version`, builds
   the NIF for each target (NIF 2.15) with
   `philss/rustler-precompiled-action`, attests it, attaches the
   `libcec_playback_nif-v0.1.0-nif-2.15-<target>.so.tar.gz` files to the
   GitHub release `v0.1.0` (creating it), and loads each Linux NIF in a
   container of its platform. Wait for all seven builds to finish.

3. Generate the checksum file from the release, in the repository
   (the `dev` environment builds the NIF from source, so this needs Rust):

   ```sh
   mix deps.get
   mix rustler_precompiled.download CecPlayback.Native --all --print
   ```

   This downloads every NIF listed in `lib/cec_playback/native.ex`
   (`targets` x `nif_versions`), prints their checksums, and writes
   `checksum-Elixir.CecPlayback.Native.exs`. It fails if any NIF is
   missing from the release: check the workflow run. The file is not
   tracked in git (`.gitignore`); it goes into the Hex package
   (`files:` in `mix.exs` includes `checksum-*.exs`).

4. Check the package:

   ```sh
   mix hex.build --unpack
   ```

   The unpacked package should contain `lib/`, the crate under
   `native/cec_playback_nif/` (`src/`, `.cargo/config.toml`, `Cargo.toml`,
   `Cargo.lock`, and no `target/`), `checksum-Elixir.CecPlayback.Native.exs`
   with seven entries, `mix.exs`, `README.md`, `CHANGELOG.md` and
   `LICENSE`. Delete the unpacked directory afterwards.

5. Publish:

   ```sh
   mix hex.publish
   ```

   This publishes the package and its documentation (it runs `mix docs`),
   asking for confirmation and your 2FA code.

6. Check it from a scratch project without Rust: add
   `{:cec_playback, "~> 0.1"}`, run `mix deps.get && mix compile`, and
   look for the "Downloading NIF" line and no build. Within an hour of
   publishing (24 hours for the first release) a broken release can be
   replaced with `mix hex.publish --replace`, or withdrawn with
   `mix hex.publish --revert 0.1.0`.

## Publishing from CI (later releases)

Hex supports Workload Identity ("Trusted Publishing") for GitHub Actions:
a job exchanges its OIDC token for a 15-minute token that can only publish
this package, so no API key is stored in GitHub. It can't publish a
package's first release, so publish 0.1.0 by hand as above. Then:

1. On hex.pm, open the package's Settings > Workload identities and add
   one: repository owner `richardwooding`, repository `cec-ex`, workflow
   `hex-publish.yml`, environment `hex`. This needs full ownership and
   2FA.
2. In the GitHub repository, create the environment `hex` (Settings >
   Environments), optionally with required reviewers.
3. For each later release, after step 2 above has finished, run the
   `hex-publish` workflow on the tag (Actions > hex-publish > Run workflow,
   "Use workflow from" the tag). It generates the checksum file from the
   release and runs `mix hex.publish --yes --wait`. New public packages
   have "staged publishing" on by default, so the release waits for an
   owner to approve it on hex.pm (`--wait` waits for that).

The alternative is a Hex API key with only `api:read` and
`publish:cec_playback` permissions in a `HEX_API_KEY` secret; Workload
Identity avoids storing one.
