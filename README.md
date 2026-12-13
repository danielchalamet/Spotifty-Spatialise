# Spotify Spatial Stereo Patch for macOS

This experimental patch enables the macOS Spatialise Stereo menu for the desktop Spotify client. The app renders through AVFoundation in its own process. The patcher updates the installed app at its existing path and can restore it later.

## Compatibility

- Apple silicon with a native ARM64 Spotify executable.
- Spotify **1.3.13.2972** played with Spatialise Stereo on a MacBook Air M1, macOS 15.8.1 and AirPods Pro. macOS showed **Fixed** selected and **Head Tracked** available.
- The adaptive patcher identifies the AVFoundation backend branch and the sample-buffer renderer initialization using instruction patterns, imports and Objective-C selector names. It applies the patch only when both sites match uniquely and verified executable padding is available. The file hash is used to match each installation to its own rollback bundle.
- Compatibility with later Spotify releases depends on their binary layout. The adaptive workflow was checked against the known build and altered test copies. A later official build has yet to be verified.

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

The patcher prepares and verifies a locally ad-hoc-signed bundle before atomically exchanging it with the installed copy. The other version stays in the hidden `.Spotify.app.spatial-patch` directory alongside Spotify. Keep that folder for rollback. After a Spotify update, run the patcher again. It checks the new executable and can create a separate rollback record if the layout matches. Older backups stay in the same folder. If the layout changed, the scan stops before patching. The patcher runs when you invoke it.

## What changes

The patch selects Spotify's existing AVFoundation audio renderer and sets `allowedAudioSpatializationFormats` before buffers are queued. This enables Apple's processing of the stereo mix. Dolby Atmos masters are a separate source format.

This repository contains source code for the patcher. Supply your own local copy of Spotify. A build with a different audio-code layout requires a patcher update.

Unofficial project. Spotify and AirPods are trademarks of their respective owners.
