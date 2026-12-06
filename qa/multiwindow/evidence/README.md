# Native multiwindow QA evidence (#180 / PR #225)

Verification-only. Downloaded copies of the workflow artifacts
(`qa-multiwindow-macos`, `qa-multiwindow-windows`) of the passing runs:

| Directory | PR #225 target | Run | Result |
|---|---|---|---|
| `ca47eec-run47711351744` | ca47eec129de7a1edcd9fd96b4366449b235af76 (rebased on focus scopes) | 47711351744 (harness 1175e84) | macOS 11/11, Windows 10/10 |
| `9786f2e-run47709682125` | 9786f2ee79637252ae0c9162339112940cf35ac5 (final candidate) | 47709682125 (harness cf701bd) | macOS 11/11, Windows 10/10 |
| `12e6b6e-run47709041192` | 12e6b6e7547cbd9dec8581f6843ad5f2274cc3f2 | 47709041192 (harness b2dc7d3) | macOS 11/11, Windows 10/10 |

Each platform directory has `result.json` (every stage and its OS/driver
observations), `fixture.log`, `provenance.txt` and screenshots. The earlier
failed runs 47708332628, 47708429129, 47708678407 and 47708888744 stopped on
harness issues (windows opened on top of each other, first click only
activates, a client usage error) and keep their artifacts in Actions.
