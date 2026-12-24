# Inter (bundled UI font)

Dagda's default interface font. The SDL host compiles these files into
every app (`dagda/sdlhost/font_bundled.odin`) unless the app is built with
`-define:DAGDA_BUNDLED_FONT=false`. See [docs/appearance.md](../../../docs/appearance.md#2-platform-font-defaults--fallback-chain).

- Version: Inter 4.1
- Source: https://github.com/rsms/inter/releases/download/v4.1/Inter-4.1.zip
- License: SIL Open Font License 1.1 (`LICENSE.txt`, from the release; the
  same text ships with packaged apps as `LICENSES/Inter-OFL-1.1.txt`)

| File | Bytes | SHA-256 |
| --- | ---: | --- |
| `Inter-4.1.zip` (release archive) | 33707794 | `9883fdd4a49d4fb66bd8177ba6625ef9a64aa45899767dde3d36aa425756b11e` |
| `InterVariable.ttf` | 879708 | `4989b125924991b90d05b2d16e0e388c48f7d5bb8b30539bbf9c755278d0ccaf` |
| `InterVariable-Italic.ttf` | 910252 | `d6f1f6a172d9e588438db9f986fd5cfad7b30f644374080a8a9d4d91e344586f` |
| `LICENSE.txt` | 4380 | `262481e844521b326f5ecd053e59b98c8b2da78c8ee1bdbb6e8174305e54935a` |

The files are unmodified copies from the archive's root. `InterVariable.ttf`
has `wght` (100 to 900) and `opsz` (14 to 32) axes; the roman font has no
italic axis, so the italic file is bundled too (opened only when italic text
is first drawn).

To update: download the new release, check its files against the published
archive, replace these files, update this table and the `#load` paths if the
names change, and regenerate any reference captures that moved.
