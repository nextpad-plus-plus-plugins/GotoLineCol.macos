# GotoLineCol (macOS)

macOS port of **Goto Line, Column** by shriprem (GPL-3,
https://github.com/shriprem/GotoLineCol, upstream v2.4.5.1) for Nextpad++:
navigate to a line + COLUMN where the column counts bytes or characters
(tab-expanded) — made for fixed-width data files. The panel also shows the
byte value, UTF-8 byte sequence, Unicode code point, block and character
name at the cursor (from the bundled UnicodeBlocks.csv / UnicodeData.ini).

## What's in the port

- Column math and the cursor-position decoder port verbatim (byte mode =
  `pos − POSITIONFROMLINE`, char mode = `SCI_GETCOLUMN`/`SCI_FINDCOLUMN`,
  the UTF-8 byte-sequence walk including invalid-sequence paths).
- Docked form → AppKit panel (`NPPM_DMM_REGISTERPANEL` + restore metadata,
  no dock-side hint); Preferences → non-modal panel; About → alert.
- Preferences keep the Windows `GotoLineCol.ini` name, `[Preferences]`
  section and keys in the plugins config dir.
- Toolbar icon via `NPPM_ADDTOOLBARICON_FORDARKMODE` (goto.png/_dark pair).
- Command-line `-n<line> -c<col>` and `-pluginMessage="GLC…"` support rides
  `NPPM_GETCURRENTCMDLINE` + `NPPN_CMDLINEPLUGINMSG` — host 1.1.5+; on
  1.1.4 the length probe returns 0 and the feature is simply dormant.

## Deliberate v1.0.0 divergences

- Windows force-refreshes the panel fields when any click gives the panel
  focus (`fillOnFocus`); here the refresh happens on show and (optionally)
  on tab change — the pref is kept and honored for those paths.
- The Preferences "tooltip duration" has no AppKit equivalent: the key is
  persisted for ini compatibility but has no effect; Show tooltips is
  honored.
- The Fluent/standard toolbar icon-set picker messages don't exist on
  macOS; one icon pair is used.
- Caret-flash thread → generation-counted `dispatch_after`.

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j8
cmake --install build
```
