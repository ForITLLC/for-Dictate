# DictateReplay source and build

`DictateReplay` is a standalone test executable. It runs the app's own vocabulary
and transcription code against a fixed corpus so a release candidate can be
compared with the previous release. It is not part of the app and is never
shipped. This folder holds its source and the digests that tie it to the app.

## Entry point

```sh
/bin/bash scripts/forit-build-replay.sh "$OUTPUT"
```

The shared Apple launcher runs this in a fresh checkout of this repository,
before any signing keychain exists.

- `OUTPUT` is the only argument: an absolute, empty directory with mode 0700,
  owned by the job user.
- `FORIT_SOURCE_COMMIT` is the full commit of this checkout. The checkout must
  be at that commit and clean.
- `FORIT_REPLAY_ANCHORS` is the absolute path of the anchors file. It must be a
  regular file, not a symbolic link.

On success `OUTPUT` holds exactly one file: `DictateReplay`, an executable thin
arm64 Mach-O with mode 0700. On any failure the exit is non-zero, one line goes
to standard error and `OUTPUT` stays empty. Nothing is written to standard
output. The build refuses to start if a signing keychain, a notary key or the
app's private delivery input is visible in its environment. It signs nothing.

## What the build does

1. It reads only committed blobs of `FORIT_SOURCE_COMMIT`. The 11 app Swift
   files, the app package lock and the file transcription implementation must
   match the digests in `reference.json`.
2. It copies the anchors file into a private work directory, hashes the copy and
   refuses unless the SHA-256 equals the one line in `anchors.sha256`.
3. It reconstructs the Swift package in that work directory: the app files, the
   five replay helpers, the lexical harness in `alias-text` and a generated
   `Build.swift`. `Build.swift` binds the commit, the FluidAudio revision and
   the qualification record from `qualification.json`, and embeds the anchors.
4. SwiftPM builds the release target with the app's FluidAudio revision. The
   resolved dependencies must match the app lock.
5. It checks that the product is a thin arm64 executable linked only against
   system libraries, then runs its identity check and its synthetic self-test.
6. Only then it moves the executable into `OUTPUT` and checks that it is the
   single file there.

## Anchors

The anchors mark positions in the fixed corpus. The corpus and the anchors are
private. They are not in this repository and must never be added to it, in any
form finer than the whole-file digest in `anchors.sha256`. Tests in this
repository use an invented anchors file with a digest supplied by the test.

A change to the anchors needs two reviewed changes: the new file where it is
kept, and the new digest here.

## Files

| File | Content |
| --- | --- |
| `Package.swift` | Swift package with the pinned FluidAudio revision |
| `Sources/DictateReplay/` | the five replay helpers |
| `alias-text/main.swift` | lexical harness; reads its cases from files given at run time |
| `anchors.sha256` | SHA-256 of the private anchors file |
| `qualification.json` | commits, SDK revisions and whole-file digests that define a qualification |
| `reference.json` | digests of the app files and of the reconstructed source packet |

`reference.json` describes the reviewed source packet. A changed app dependency
or one of the 11 app files needs a reviewed update of that file.

No dictionary content, lexical case, recording, transcript, model file, signing
material or prebuilt executable belongs here. Building establishes no accuracy
result. The comparison run is a separate, authorized step.
