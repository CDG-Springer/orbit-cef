# orbit-cef

Builds the [Chromium Embedded Framework](https://github.com/chromiumembedded/cef)
for Windows x64 on GitHub's free runners, with H.264/AAC and four patches.

| | |
|---|---|
| CEF | 158.0.6+g23f1736, branch 8127 |
| Chromium | 158.0.8127.89 |
| Build | release, official, sandbox on, PGO, no symbols |
| Codecs | `proprietary_codecs=true ffmpeg_branding=Chrome` |

## Patches

| Patch | What it does |
|---|---|
| `chromium-save-prompt-seam.patch` | Offers the password manager's save and update question to an embedder without a Chrome window. The password never leaves Chromium. |
| `cef-save-prompt-bridge.patch` | Exports that as `bark_passwords_set_handler` and `bark_passwords_answer`. |
| `cef-password-manager-pages.patch` | Lets `chrome://password-manager` and `chrome://password-manager-internals` open. |
| `cef-media-float.patch` | Exports `orbit_media_can_float`, `orbit_media_float` and `orbit_media_unfloat`, which float a playing video in Picture in Picture. |

They are unmodified copies from [emilnator/orbit](https://github.com/emilnator/orbit).
The name says which tree a patch is for: `chromium-` or `cef-`. The added
functions are looked up by name in `libcef.dll`; CEF's own API is unchanged.

## Building

*Actions > Build CEF > Run workflow*. Nothing runs by itself.

1. *Check the patches* applies them to the real sources in a few minutes
   (`only_check` stops there). It runs anywhere with git and Python, too:
   `CEF_WORK=<new folder> scripts/build.sh check-patches`.
2. *Build 1* to *5* are one build of about 14 hours, handed from job to job as an
   artifact. The patched files are compiled first. Jobs that are not needed are
   skipped.
3. *Publish* makes a release with the archive, `args.gn`, `SHA256SUMS` and a
   build attestation.

Do not push to the default branch while a build runs: GitHub can refuse the
release a tag on a commit whose workflow is no longer the current one.

For another CEF version, change the pins at the top of `scripts/build.sh` and
the version in the workflow's last job, and check the patches.

## Using a release

The archive is laid out for the crate `cef-dll-sys` 158.0.0+158.0.6. Check it,
unpack it into a folder and point `CEF_PATH` at that folder:

```sh
sha256sum -c SHA256SUMS
gh attestation verify orbit-cef-158.0.6-windows64.tar.bz2 --repo <this repository>
mkdir cef && tar -xjf orbit-cef-158.0.6-windows64.tar.bz2 -C cef
export CEF_PATH="$PWD/cef"   # holds 158.0.6/cef_windows_x86_64
```

`orbit-cef-build.json` in it lists the patches that went in.

## Licences

- Scripts and workflow: [MIT](LICENSE), adapted from
  [dray-cef](https://github.com/monorepo-labs/dray-cef),
  [BoCEFwPC](https://github.com/KodeinKoders/BoCEFwPC) and the projects they name.
- `patches/`: from a project under the [GPL-3.0](LICENSES/GPL-3.0.txt). They change
  files of CEF, which is under a [BSD licence](LICENSES/CEF-BSD-3-Clause.txt), and
  of Chromium, also BSD.
- The binaries: Chromium, CEF and what they contain (`LICENSE.txt` and
  `CREDITS.html` in the archive), FFmpeg under the LGPL, with the patches above.
  Their source is CEF and Chromium at the versions above plus this repository.

H.264 and AAC are covered by patents in many countries. Whoever distributes
these binaries, or a program that contains them, answers for the licences that
apply.
