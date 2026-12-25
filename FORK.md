# eli0shin/xtool

A fork of [xtool](https://github.com/xtool-org/xtool) that publishes a prebuilt Linux xtool with a
few fixes, for building eli0shin's apps on GitHub's Linux runners. Nothing is sent upstream from
here.

## The patches

`build: link package products of Xcode projects on Linux` (`Sources/XToolSupport/XcodeBuildDescriber.swift`).
On Linux, building an Xcode project that depends on a Swift package product fails with Libtool's
"LinkFileList is empty". The patch makes those product targets link the way xtool already links
SwiftPM packages.

`build: apply the package traits an Xcode project sets` (`Sources/XSwiftPM/SwiftPMPIFGenerator.swift`).
xtool ignored the `traits` of an Xcode project's packages and always used their defaults. Now, as in
Xcode, a list enables just those traits, and an empty list in a `project.pbxproj` enables none.
SwiftPM rejects a list, even an empty one, for a package that declares no traits; Xcode ignores it.

Upstream's workflows that the fork doesn't need (macOS and iOS builds, the
integration tests, upstream's release and Homebrew tap) are limited to `xtool-org/xtool`.

## Releases

A tag `<upstream version>-eli.<n>` (`2.0.0-beta.5-eli.1`) runs `.github/workflows/fork-release.yml`.
The workflow builds xtool with upstream's Linux build, publishes `xtool-<tag>-linux-<arch>.tar.gz`
with its `.sha256`, then downloads the published file on a fresh runner and runs `xtool --version`.
The tarball holds `xtool/`, the unpacked AppImage, so it needs no FUSE: run `xtool/AppRun`.

## Taking in a new upstream version

1. `git fetch upstream --tags`, then `git push origin <upstream tag>`. The release checks that it
   contains that tag.
2. On a branch from `main`, `git merge <upstream tag>` and resolve the conflicts. If upstream now
   fixes one of these itself, revert that patch. Open a PR against `main`
   (`gh pr create --repo eli0shin/xtool`) and merge it with a merge commit.
3. Tag the merge `<upstream tag>-eli.1` and push the tag. Later releases of the same upstream
   version use `-eli.2` and so on.
