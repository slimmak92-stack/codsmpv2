# CustomSkins

Adds custom skins to GTA SA / SA-MP **without replacing any vanilla skin**.
A small C++ DLL registers new ped model IDs (312-319) and loads your DFF/TXD
into them; a MoonLoader script provides the commands.

Target: GTA SA 1.0 US, SA-MP 0.3.7, MoonLoader. Client-side only
(other players still see the skin the server gave you).

## Build
Push to GitHub. Actions builds an **x86** DLL; download the `CustomSkins`
artifact from the run. Or locally:

    cmake -S . -B build -A Win32
    cmake --build build --config Release

## Install
Copy from the artifact into your GTA folder:

    moonloader/customskins.lua
    moonloader/customtoys.lua
    moonloader/lib/customskins_core.dll
    custom_models/            (skins: NAME.dff + NAME.txd pairs)
    custom_toys/              (toys:  NAME.dff + NAME.txd pairs)

## Commands
    /models          list skins
    /model <name>    wear (prefix/substring match ok)
    /model off       restore original skin
    /reloadmodels    rescan custom_models
    /autoskin        toggle auto-load on join

## Notes
- **Unlimited skins**: put as many DFF/TXD pairs as you like in `custom_models`. The DLL keeps a
  pool of 8 free model ids (312-319) and recycles them: when the pool is full, the
  least-recently-used skin (never the one you are wearing) is unloaded and its id reused.
  Switching back to an unloaded skin just reloads it. Don't raise `MAX_SLOTS` past 8:
  ids 320+ are vanilla weapon models.
- DLL error codes: -2 no slots, -3/-4 txd, -5 AddPedModel, -6/-7 dff, -8 exception caught.
- Untested on other game versions; addresses are 1.0 US only.

## Custom toys (customtoys.lua)
Attach any DFF/TXD to a bone (head, hands, spine...) and fit it with an in-game
gizmo. Client-side only.

    /toys             menu: worn toys, add, sets, options
    /toy <name>       wear / remove by (partial) name
    /toyedit [name]   gizmo editor: drag X/Y/Z, MOVE/ROTATE/SCALE/BONE/VALUES/RESET/SAVE
    /toyclear         remove all
    /toyset <n>       wear a saved set  (/toyset save <n>, /toyset del <n>)

Editor: hold right mouse to turn the camera, SHIFT while dragging to snap.
Fits are saved per outfit (per custom skin / vanilla skin id) in CustomToys.ini.
Toys use model ids 380-385 (6 at once; unused in vanilla) and follow the bone's
position, but rotate with the ped's heading, not the bone's own rotation.
