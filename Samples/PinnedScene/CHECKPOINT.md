# Headless checkpoint smoke

From the engine repository root on a Mac with a Swift 6 toolchain, create an external working directory containing only the consumer's sources, scripts, manifest and lockfile. SwiftPM resolves the exact public pin, then builds the sample executable with two jobs.

```sh
starter=$(mktemp -d)
sample=Samples/PinnedScene
cp -R "$sample/Package.swift" "$sample/Package.resolved" "$sample/Sources" "$sample/Scripts" "$starter/"
cd "$starter"
swift build -j 2 -c release --force-resolved-versions --product PinnedScene
bin="$(swift build -j 2 -c release --show-bin-path)/PinnedScene"
python3 Scripts/check.py "$bin"
"$bin" --checkpoint > approach.json
"$bin" --resume-check < approach.json
```

`--checkpoint` advances the same scene session used for native play by 40 rightward steps and emits the game state just before the action. `--resume-check` reads one checkpoint from standard input through EOF, restores the camera and game state, presses action once, and prints the restored state, camera offset, result and whether the snapshot changed. A saved approach should complete. Starting at offset zero should leave the panel inactive. Reloading a completed state should leave it complete.

The sample's version-1 checkpoint is UTF-8 JSON, for example `{"version":1,"state":{"offset":2,"completed":false}}`. Inputs may contain 1–1,024 bytes. The offset must fit the movement range (−3 to 3). A completed state must be within the panel's activation tolerance. Empty, oversized, truncated, inconsistent and unknown-version inputs fail with a nonzero exit. The loader only reads the supplied bytes. To recover from a rejected file, keep it and generate a fresh checkpoint under a new filename. The smoke compares a fresh process with the uninterrupted route and exercises both size boundaries. Persistent slots, migration between released formats and hardware input are open.
