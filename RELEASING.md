# Releasing tinyasr_for_dart

A release is a GitHub release with twelve native libraries
(`libtinyasr-<target>.<dylib|so|dll>`), the two WebAssembly modules
(`tinyasr.wasm`, `tinyasr-relaxed.wasm`) and `SHA256SUMS`, and the pub.dev package
whose `lib/src/native_hashes.dart` pins those libraries. The hashes exist only
after the build, so the package is published from a commit made after the tag.

## Once, on GitHub

- Create an environment named `pub.dev`. If you restrict what may deploy to it,
  use a *tag* rule `v*` (a branch rule rejects tag runs).
- `main` must accept a push from `github-actions[bot]`.

## Every release

1. Set the version in `pubspec.yaml` and `lib/src/release_info.dart`, and add a
   `## <version>` section to `CHANGELOG.md`. Commit, push, wait for `ci`.
2. Optional dry run: Actions → release → Run workflow. It builds, packages
   (artifact `release-bundle`) and runs `dart pub publish --dry-run`. It creates
   no release, publishes nothing and pushes nothing.
3. Tag and push:

   ```sh
   git tag v<version>
   git push origin v<version>
   ```

`release.yml` then checks that the tag and versions agree, builds and tests
through `ci.yml`, creates a draft release with the CHANGELOG section as notes,
publishes that release, commits the hashes, runs the pub.dev dry run, publishes
to pub.dev (only when the repository variable `PUB_PUBLISH_ENABLED` is `true`),
and puts the hash commit on `main`.

## The first release (0.1.0)

pub.dev accepts publishing from GitHub Actions only for a package that already
exists.

1. Leave `PUB_PUBLISH_ENABLED` unset and release as above. The workflow stops
   after the GitHub release and the hash commit.
2. Publish from that commit on your machine:

   ```sh
   git switch main && git pull
   dart pub publish --dry-run
   dart pub publish
   ```

   `main` should be the tag plus the hash commit. If it has moved on, publish
   from a checkout of the tag with the hash commit cherry-picked.
3. On pub.dev, package → Admin → Automated publishing, enable GitHub Actions
   with repository `huanglizhuo/tinyasr_for_dart`, tag pattern `v{{version}}`
   and environment `pub.dev`.
4. On GitHub, set the repository variable `PUB_PUBLISH_ENABLED` to `true`.

## After publishing

In a fresh app, `flutter pub add tinyasr_for_dart` and run it: this downloads
the libraries from the release.

## When something fails

- **Before the release was made public:** delete the draft
  (`gh release delete v<version>`) and the tag
  (`git push origin :refs/tags/v<version>`), fix, tag again.
- **After it was made public, before pub.dev accepted the version:** re-run the
  failed jobs (`gh run rerun <run-id> --failed`). If the workflow itself needs a
  fix, write the hashes and publish by hand:

  ```sh
  gh release download v<version> -p SHA256SUMS
  tool/update_native_hashes.sh SHA256SUMS && rm SHA256SUMS
  git commit -m "chore: native hashes for v<version>" lib/src/native_hashes.dart
  dart pub publish
  ```

  Do not replace the assets of a published version.
- **The push to `main` failed:** the package is already published. Commit the
  hashes to `main` by hand (the first three commands above); do not publish
  again.
