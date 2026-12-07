# Publishing to the Steam Workshop

The in-game steps for Barotrauma 1.15.34.1. One package, `ProperCleanup`, no add-ons. UI names in quotes
are the game's English texts, cited as `EnglishVanilla.xml:<line>` (in
`<Barotrauma>/Content/Texts/English/`). Names marked *(Steam)* are Steam's own web pages, not game texts.
Steps that name no line number name a UI element only.

## Before you start

- [ ] The in-game test in [TESTING.md](../../TESTING.md) passes. Don't upload before it does.
- [ ] The preview image is `docs/workshop/previews/proper-cleanup.png`: 512x512, under 1 MB (the game refuses
  a larger file: `EnglishVanilla.xml:230`). `pwsh -File docs/workshop/make_preview.ps1` redraws it.
- [ ] The source link in the description works: `https://github.com/Co0pDawg/Baro-Proper-Cleanup`. The repo
  did not exist when this was written. Create it (ask first, it is outward-facing) or remove the "Source"
  section from `docs/workshop/proper-cleanup.bbcode` before publishing.
- [ ] Copy `ProperCleanup/` to `<Barotrauma>/LocalMods/ProperCleanup`. Replace any old copy completely.

### Two things the publish button does to the filelist

- **The Title becomes the package name.** The Title box starts with the package name, and the published
  copy's filelist gets `name` = the Title. Leave the Title exactly as it is: `Proper Cleanup`.
- **The LocalMods filelist is rewritten.** After a publish the game saves the LocalMods filelist again
  with the new `steamworkshopid`. The rewrite can drop XML comments and set `gameversion` to the running
  game. So copy back only the `steamworkshopid` attribute, never the whole file.

## 1. Publish as Hidden

1. Main menu: "Mods" (`settingstab.mods`, `EnglishVanilla.xml:177`).
2. The "Publish" tab (`workshopmenutab.publish`, `EnglishVanilla.xml:277`).
3. Under "Not published" (`EnglishVanilla.xml:285`), select **Proper Cleanup**.

## 2. Fill in the form

| Field | Text key | Value |
|---|---|---|
| "Preview Image", "Browse..." | `EnglishVanilla.xml:205-206` | `docs/workshop/previews/proper-cleanup.png` |
| "Title" | `EnglishVanilla.xml:201` | Leave it: `Proper Cleanup` |
| "Description" | `EnglishVanilla.xml:202` | Paste all of `docs/workshop/proper-cleanup.bbcode` |
| "Mod version" | `EnglishVanilla.xml:283` | Check it reads `0.1.0`, the filelist's `modversion` |
| "Change note" | `EnglishVanilla.xml:211` | The 0.1.0 section of `CHANGELOG.md`, without the `#`, `**` and backtick marks |
| "Tags" | `EnglishVanilla.xml:203`, `9474-9475` | "Gameplay mechanics" and "QOL" |
| "Visibility" | `EnglishVanilla.xml:259`, `263` | "Hidden" |

Tags must come from the game's list: "Submarine", "Item", "Art", "Environment", "Monster", "Mission",
"Event set", "Total conversion", "Item assembly", "Language" (`EnglishVanilla.xml:239-248`), and
"Outpost", "Beacon station", "Wreck", "Ruin", "Weapons", "Equipment", "Medical", "Gameplay mechanics",
"QOL", "Client-side", "Server-side", "Outdated", "Game mode", "Library" (`EnglishVanilla.xml:9467-9480`).
"Gameplay mechanics" and "QOL" are the closest to a bot AI change. "Server-side" also fits where the mod
runs, but whether clients need it is not confirmed, so leave it off until check 17 in TESTING.md is done.

Then press "Publish item" (`EnglishVanilla.xml:215`). On success the game says "... is now available in
the Steam Workshop!" (`EnglishVanilla.xml:227`). If the item needs the Workshop legal agreement, the game
opens it in the Steam overlay; accept it.

## 3. Copy the Workshop id back to the repo

Open `<Barotrauma>/LocalMods/ProperCleanup/filelist.xml` and copy its `steamworkshopid="..."` attribute
into `ProperCleanup/filelist.xml` in the repo, on the `<contentpackage>` element. Change nothing else in
the repo copy.

## 4. Add the required item

On the item's Steam page *(Steam)*, use "Add/Remove Required Items" to add **Lua For Barotrauma**
(Workshop id 2559634234) as a required item.

## 5. Subscribe test

1. "Mods", then "Installed mods" (`EnglishVanilla.xml:275`). Disable the LocalMods copy of Proper Cleanup.
2. The game downloads and installs the Workshop copy right after the publish, so it should already be
   listed. Subscribe to the Hidden item on Steam only if it is missing (the owner can see Hidden items).
   Enable the Workshop copy.
3. Start a round and open the console (F3). Check the load line `[ProperCleanup] loaded (v0.1.0)` and that
   `propercleanup` prints its status.
4. Disable the Workshop copy and enable the LocalMods copy again for development.

## 6. Switch to Public

Set the item's visibility to Public on its Steam page *(Steam)*, or in the game: "Publish" tab, select the
item under "Published" (`EnglishVanilla.xml:284`), "Visibility" "Public" (`EnglishVanilla.xml:261`), then
"Update" (`EnglishVanilla.xml:314`).

## 7. Mod Support Bot

Give Mod Support Bot the Workshop link.

## 8. Updating later

1. Bump `modversion` in `ProperCleanup/filelist.xml` and `VERSION` in `ProperCleanup/Lua/Autorun/init.lua`
   to the same number. Add a `CHANGELOG.md` entry.
2. Copy `ProperCleanup/` to `LocalMods/ProperCleanup` as before. Check that the LocalMods filelist still
   has the `steamworkshopid` from step 3. Without it the game publishes a new Workshop item instead of
   updating this one.
3. "Mods", "Publish" tab, select the item under "Published". Check "Mod version". Paste the new
   CHANGELOG entry as the "Change note" and press "Update" (`EnglishVanilla.xml:314`).
