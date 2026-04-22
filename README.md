# memoPlay

iOS app that plays Voice Memos folders as playlists.

## Setup

Install tooling:

```sh
brew bundle
```

Generate the Xcode project from `project.yml`:

```sh
xcodegen generate
open memoPlay.xcodeproj
```

`memoPlay.xcodeproj` is not committed — regenerate it whenever `project.yml` or the source tree changes.

## Project layout

- `project.yml` — xcodegen definition, source of truth for targets and build settings.
- `App/` — SwiftUI host app sources.
- `Brewfile` — developer tooling dependencies.

## Tickets

Work is tracked in Linear project [memoPlay](https://linear.app/prescient-dev/project/memoplay-750c4edb11e4) (team `PRE`).
