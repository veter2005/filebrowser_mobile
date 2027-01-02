# Working in this repository

Flutter Android client for Filebrowser Quantum; a fork of
`jjshoots/filebrowser_mobile` (remote `upstream`). `origin` is public: keep
server addresses, device serials, personal file names and screenshots of the
owner's data out of commits.

## Read before you change

- **Streaming, cache, tokens, audio player, equalizer, photo or video viewer**:
  [docs/MEDIA.md](docs/MEDIA.md).
- **Android Auto, manifests, Gradle package variants, head-unit (DHU) or phone
  testing**: [docs/ANDROID_AUTO.md](docs/ANDROID_AUTO.md).
- **Server API and file layout**: "How it talks to the server" and "Project
  layout" in [README.md](README.md).
- **Checks, integration tests, releases**: [CONTRIBUTING.md](CONTRIBUTING.md).
- **On the owner's mini PC**: `~/tools/README.md` describes the installed SDK,
  the phone and the DHU helper scripts.

## Invariants

- One code base builds two packages. Quantum Files (default) is a parked app,
  Quantum Music (`-P carMusic=true`) is a car media app. Android Auto hides the
  parked UI of a package that is also a media app, so a manifest entry for one
  role goes into `src/carFiles` or `src/carMusic`, never `src/main`.
- Video stays off the car screen while driving. Leave Android Auto's parking
  restriction in force; audio is the supported option on the move.
- Quantum v2 serves media only as byte ranges of at most 4 MiB. Players go
  through `MediaStreamProxy`, not the server URL.
- `android/app/debug.keystore` is committed on purpose: with it a new debug
  build installs over the old one and keeps the login.
- A push to `main` that touches `pubspec.yaml` starts the Release workflow. It
  fails until the four signing secrets listed in `release.yml` exist, and it
  builds Quantum Files only.

## Finishing a change

1. `flutter analyze` is clean and `flutter test --exclude-tags integration`
   passes.
2. A manifest or Gradle change builds in both variants.
3. A change to a viewer or player is checked on the phone **and** in the DHU.
   The phone turns its screen, the car cannot, and a fix for one has already
   broken the other.
4. User-visible changes are in `CHANGELOG.md`, and the document above that
   describes the area is still true.
5. Work is on a branch and its CI is green. The owner decides on the merge to
   `main`; merges use `--no-ff`.
