# Spotify Spatial Stereo Patch for macOS

This experimental patch enables the macOS Spatialise Stereo menu for the desktop Spotify client. The app renders through AVFoundation in its own process. The patcher updates the installed app at its existing path and can restore it later.

## Supported build

- Apple silicon.
- Spotify **1.3.13.2972**, ARM64 executable with SHA-256 `14bc7cabd3d0aa79b5320e8acc08f5a6def26dab3fa20b104a1f952e7452a562`.
- Spatialise Stereo was observed on a MacBook Air M1, macOS 15.8.1 and AirPods Pro. macOS showed **Fixed** selected and **Head Tracked** available. The install and rollback workflow was tested separately on a test bundle.

## Patch and restore

1. Quit Spotify. The patcher looks for `~/Applications/Spotify.app` first and then `/Applications/Spotify.app`. It shows the selected path before asking to apply or restore.
2. Extract the ZIP and open **Patch-Spotify.command** in Finder. Enter **p** to apply the patch.
3. Reopen Spotify at the same path. Play a track and choose **Fixed** or **Head Tracked** in the macOS Sound menu for your AirPods.
4. To restore the original, quit Spotify, run **Patch-Spotify.command** again and enter **r**.

CLI usage for the default location:

```bash
./Patch-Spotify.command --check
./Patch-Spotify.command --patch
./Patch-Spotify.command --rollback
```

Append `--app "/absolute/path/Spotify.app"` for a different install. The parent folder must be writable and its filesystem must support atomic directory exchange. If your account cannot modify `/Applications`, move Spotify to `~/Applications` in Finder before patching. You can also invoke the file via `/bin/bash ./Patch-Spotify.command`.

The patcher prepares and verifies a locally ad-hoc-signed bundle before atomically exchanging it with the installed copy. The other version stays in the hidden `.Spotify.app.spatial-patch` directory alongside Spotify. Keep that folder for rollback. If the installed executable changes externally, including through an app update, the patcher leaves it in place and preserves the backup. It does not monitor Spotify or detect playback issues automatically.

## What changes

The patch selects Spotify's existing AVFoundation audio renderer and sets `allowedAudioSpatializationFormats` before buffers are queued. This enables Apple's processing of the stereo mix. Dolby Atmos masters are a separate source format.

This repository contains source code for the patcher. Supply your own local copy of Spotify. Each new executable build requires separate analysis and testing.

Unofficial project. Spotify and AirPods are trademarks of their respective owners.
