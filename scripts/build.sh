#!/usr/bin/env bash
# Builds CEF for Windows x64 with H.264/AAC and the patches in patches/, in
# stages that fit GitHub's six hour jobs. See README.md.
#
#   check-patches  fetch only the files the patches change, and apply them
#   prepare        free disk space, find Visual Studio, install the Windows SDK
#   fetch          check out CEF and Chromium, patch, configure
#   build          compile until the job's time is nearly up
#   package        check the result and make the release files
#   save, restore  hand the whole tree to the next job
#
# Everything but check-patches changes the machine it runs on (it deletes
# toolsets and stops compilers), so it refuses to run outside GitHub Actions.
#
# Adapted from https://github.com/monorepo-labs/dray-cef and the projects it
# comes from (MIT, see LICENSE).
set -euo pipefail

# The exact CEF that the crate cef-dll-sys 158.0.0+158.0.6 binds. A bump
# changes all of these.
CEF_VERSION=158.0.6+g23f1736+chromium-158.0.8127.89
CEF_BRANCH=8127
CEF_COMMIT=23f1736e2d5e65155607a588e09ab3efd254dd38
CHROMIUM_VERSION=158.0.8127.89
CHROMIUM_COMMIT=1de57fa19722fa6d6841d4f596c394d015580656
WINDOWS_SDK=10.0.28000.0
WINDOWS_SDK_URL="https://go.microsoft.com/fwlink/?linkid=2382519"

# CEF adds what it needs itself (Widevine, the sandbox bootstrap, ...).
GN_DEFINES_CEF="is_official_build=true proprietary_codecs=true ffmpeg_branding=Chrome symbol_level=0 treat_warnings_as_errors=false"
# make_distrib.py packs the two bootstrap programs, which carry the sandbox.
TARGETS=(cefclient bootstrap bootstrapc)
# What the patches add or change, compiled before everything else ("^" is
# ninja's "what is made from this source"), so that a patch that does not
# compile fails in the first job.
PATCHED=(
  ../../cef/libcef/browser/embedder_media.cc^
  ../../cef/libcef/browser/embedder_passwords.cc^
  ../../cef/libcef/browser/alloy/alloy_browser_host_impl.cc^
  ../../chrome/browser/ui/passwords/manage_passwords_ui_controller.cc^
)
# Only compiled by FFmpeg's "Chrome" branding.
CODECS=(h264dec aacdec_float)
# Large test data that this build does not read.
PRUNE=(third_party/blink/web_tests chrome/test/data content/test/data)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JOB_TEMP="${RUNNER_TEMP:-/tmp}" # not TMP, which every program reads
# The same short path in every job: the build files refer to it.
WORK="${CEF_WORK:-/c/cef}"
SRC="$WORK/chromium/src"
OUT="$SRC/out/Release_GN_x64"
NINJA="$SRC/third_party/ninja/ninja"
STATE="$JOB_TEMP/cef-state"
RELEASE="$JOB_TEMP/cef-release"

export DEPOT_TOOLS_WIN_TOOLCHAIN=0 # the installed Visual Studio, not Google's

fail() {
  echo "::error::$*" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# Sources and patches, the same code for the quick check and the real build

verify_sources() {
  local actual
  actual="$(git -C "$SRC/cef" rev-parse HEAD)"
  [[ "$actual" == "$CEF_COMMIT" ]] || fail "The CEF checkout is $actual, not $CEF_COMMIT."
  actual="$(git -C "$SRC" rev-parse HEAD)"
  [[ "$actual" == "$CHROMIUM_COMMIT" ]] || fail "The Chromium checkout is $actual, not $CHROMIUM_COMMIT."
  # CEF's own version tool, which also names the archive: it reads CEF's
  # history and Chromium's chrome/VERSION.
  actual="$(python "$SRC/cef/tools/cef_version.py" current | tr -d '\r')"
  [[ "$actual" == "$CEF_VERSION" ]] || fail "The checkout is CEF $actual, not $CEF_VERSION."
  echo "Sources: CEF $actual"
}

# chromium-*.patch is for chromium/src and cef-*.patch for the CEF inside it.
tree_of_patch() {
  case "$(basename "$1")" in
    chromium-*.patch) echo "$SRC" ;;
    cef-*.patch) echo "$SRC/cef" ;;
    *) fail "$1 has to be named chromium-*.patch or cef-*.patch, for the tree it changes." ;;
  esac
}

files_of_patch() { sed -n 's|^+++ b/||p' "$1" | tr -d '\r'; }

apply_patches() {
  local patch tree name file
  for patch in "$ROOT"/patches/*.patch; do
    name="$(basename "$patch")"
    tree="$(tree_of_patch "$patch")"
    # Below the top of a repository, git apply skips files without a word.
    [[ -e "$tree/.git" ]] || fail "$tree is not the top of a git checkout."
    if [[ "$tree" == "$SRC" ]]; then
      # CEF patches Chromium after us: no file may be in both.
      for file in $(files_of_patch "$patch"); do
        ! grep -lF "+++ $file" "$SRC"/cef/patch/patches/*.patch ||
          fail "patches/$name and the CEF patch above both change $file."
      done
    fi
    git -C "$tree" apply --check "$patch" || fail "patches/$name does not apply to CEF $CEF_VERSION."
    git -C "$tree" apply "$patch" || fail "patches/$name failed halfway."
    git -C "$tree" apply --reverse --check "$patch" || fail "patches/$name did not go in."
    echo "Applied patches/$name"
  done
}

# CEF whole (its version is counted from its history), and of Chromium the
# commit without its files (listing them alone takes long), then the few files
# that are needed, one by one.
check_patches() {
  local file chromium=https://chromium.googlesource.com/chromium/src
  [[ ! -e "$WORK" ]] || fail "$WORK exists already; set CEF_WORK to a new folder."
  mkdir -p "$SRC"
  git init -q "$SRC"
  git -C "$SRC" fetch -q --depth 1 --filter=tree:0 "$chromium" "refs/tags/$CHROMIUM_VERSION"
  git -C "$SRC" update-ref --no-deref HEAD FETCH_HEAD
  # "--- a/" leaves out the files a patch adds.
  for file in chrome/VERSION $(sed -n 's|^--- a/||p' "$ROOT"/patches/chromium-*.patch); do
    mkdir -p "$SRC/$(dirname "$file")"
    curl -fsSL --retry 5 "$chromium/+/$CHROMIUM_COMMIT/$file?format=TEXT" | base64 -d > "$SRC/$file" ||
      fail "Could not fetch Chromium's $file."
  done
  git clone -q --branch "$CEF_BRANCH" https://github.com/chromiumembedded/cef.git "$SRC/cef"
  git -C "$SRC/cef" checkout -q "$CEF_COMMIT"
  verify_sources
  apply_patches
  echo "Every patch applies to CEF $CEF_VERSION."
}

# ---------------------------------------------------------------------------
# The runner

prepare() {
  free_disk
  choose_drive
  git config --global core.longpaths true
  command -v zstd > /dev/null || fail "This runner image has no zstd."
  use_visual_studio
  install_windows_sdk
  df -h /c /d 2> /dev/null || true
}

# Toolsets of the image that Chromium does not need. A failure only costs space.
free_disk() {
  local tool
  rm -rf /c/Android "/c/Program Files (x86)/Android" /c/ghcup /c/Strawberry /c/rtools* \
    "/c/Program Files/dotnet" "/c/Program Files/MongoDB" "/c/Program Files/PostgreSQL" \
    /c/msys64 /c/Miniconda 2> /dev/null || true
  for tool in "${RUNNER_TOOL_CACHE:?}"/*; do
    if [[ "$(basename "$tool")" != Python ]]; then rm -rf "$tool" 2> /dev/null || true; fi
  done
}

# The tree and the temporary files go on the drive with the most room.
choose_drive() {
  local drive=c
  if [[ -d /d ]] && (( $(df -k /d | awk 'NR == 2 { print $4 }') > $(df -k /c | awk 'NR == 2 { print $4 }') )); then
    drive=d
  fi
  mkdir -p "/$drive/tmp" "/$drive/vpython"
  echo "Working in /$drive/cef"
  {
    echo "CEF_WORK=/$drive/cef"
    # Backslashes: the batch files of depot_tools read these.
    printf 'TEMP=%s:\\tmp\n' "${drive^}"
    printf 'TMP=%s:\\tmp\n' "${drive^}"
    printf 'VPYTHON_VIRTUALENV_ROOT=%s:\\vpython\n' "${drive^}"
  } >> "$GITHUB_ENV"
}

# The compiler is Chromium's own clang; the C runtime and ATL are Visual
# Studio's. CEF makes Chromium take the version it is told.
use_visual_studio() {
  local vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe" vs major year msvc
  vs="$("$vswhere" -latest -products '*' -property installationPath | tr -d '\r')"
  [[ -n "$vs" ]] || fail "vswhere found no Visual Studio."
  major="$("$vswhere" -latest -products '*' -property installationVersion | tr -d '\r' | cut -d. -f1)"
  case "$major" in
    17) year=2022 ;;
    18) year=2026 ;;
    *) fail "This runner image has Visual Studio $major; Chromium $CHROMIUM_VERSION knows 17 (2022) and 18 (2026)." ;;
  esac
  for msvc in "$(cygpath -u "$vs")"/VC/Tools/MSVC/*; do
    if [[ -d "$msvc/lib/x64" && -d "$msvc/atlmfc/lib/x64" ]]; then
      echo "Visual Studio $year at $vs"
      printf 'GYP_MSVS_VERSION=%s\nvs%s_install=%s\n' "$year" "$year" "$vs" >> "$GITHUB_ENV"
      return
    fi
  done
  fail "Visual Studio at $vs has no x64 C runtime and ATL."
}

# The one version Chromium asks for, with its debuggers (dbghelp.dll).
install_windows_sdk() {
  local kits="/c/Program Files (x86)/Windows Kits/10" setup="$JOB_TEMP/winsdksetup.exe" signer
  if [[ ! -d "$kits/Lib/$WINDOWS_SDK/um/x64" || ! -f "$kits/Debuggers/x64/dbghelp.dll" ]]; then
    echo "Installing Windows SDK $WINDOWS_SDK"
    curl -fsSL --retry 5 -o "$setup" "$WINDOWS_SDK_URL"
    signer="$(powershell.exe -NoProfile -Command "\$s = Get-AuthenticodeSignature '$(cygpath -w "$setup")'; \"\$(\$s.Status) \$(\$s.SignerCertificate.Subject)\"" | tr -d '\r')"
    [[ "$signer" == "Valid "*" O=Microsoft Corporation,"* ]] || fail "The Windows SDK installer is not signed by Microsoft: $signer"
    "$setup" //features + //quiet //norestart //ceip off
  fi
  [[ -d "$kits/Lib/$WINDOWS_SDK/um/x64" && -f "$kits/Debuggers/x64/dbghelp.dll" ]] ||
    fail "Windows SDK $WINDOWS_SDK is not installed."
}

# ---------------------------------------------------------------------------
# The build

fetch() {
  local codec
  mkdir -p "$WORK"
  curl -fsSL --retry 5 -o "$WORK/automate-git.py" \
    "https://raw.githubusercontent.com/chromiumembedded/cef/$CEF_COMMIT/tools/automate/automate-git.py"
  # CEF's own tool: depot_tools at the commit CEF pins, CEF, the Chromium CEF
  # asks for and what Chromium downloads for itself (clang, rust, ...). It
  # would also build, but cannot stop and carry on.
  python "$WORK/automate-git.py" --download-dir="$WORK" --depot-tools-dir="$WORK/depot_tools" \
    --branch="$CEF_BRANCH" --checkout="$CEF_COMMIT" --no-chromium-history --with-pgo-profiles \
    --x64-build --no-debug-build --no-build --no-distrib
  rm -rf "$WORK/cef" # src/cef is a copy of it

  verify_sources
  grep -q "^SDK_VERSION = '$WINDOWS_SDK'" "$SRC/build/vs_toolchain.py" ||
    fail "Chromium asks for another Windows SDK than $WINDOWS_SDK."
  apply_patches

  # CEF's generated files, CEF's patches to Chromium, args.gn and gn gen.
  (cd "$SRC/cef" && GN_DEFINES="$GN_DEFINES_CEF" GN_OUT_CONFIGS="$(basename "$OUT")" CEF_ENABLE_AMD64=1 \
    python tools/gclient_hook.py)
  cat "$OUT/args.gn"
  grep -q 'proprietary_codecs *= *true' "$OUT/args.gn" || fail "args.gn lacks proprietary_codecs=true."
  grep -q 'ffmpeg_branding *= *"Chrome"' "$OUT/args.gn" || fail "args.gn lacks ffmpeg_branding=\"Chrome\"."
  for codec in "${CODECS[@]}"; do
    grep -rqsF --include='*.ninja' "/$codec.c" "$OUT/obj/third_party/ffmpeg" ||
      fail "FFmpeg is configured without $codec.c."
  done
  "$NINJA" -C "$OUT" -n "${PATCHED[@]}" > /dev/null || fail "The patched files are not part of the build."
  prune
  echo "Steps to run: $("$NINJA" -C "$OUT" -n "${TARGETS[@]}" | grep -c '^\[')"
}

# Less to hand from job to job. Put back if the build turns out to need it.
prune() {
  local dir trash="$WORK/pruned"
  for dir in "${PRUNE[@]}"; do
    [[ -d "$SRC/$dir" ]] || continue
    if grep -qF "../../$dir/" "$OUT/build.ninja.d"; then continue; fi # gn reads it
    mkdir -p "$trash/$(dirname "$dir")"
    mv "$SRC/$dir" "$trash/$dir"
  done
  if ! "$NINJA" -C "$OUT" -n "${TARGETS[@]}" > /dev/null; then
    echo "::warning::The build needs the test data; keeping it."
    for dir in "${PRUNE[@]}"; do
      if [[ -d "$trash/$dir" ]]; then mv "$trash/$dir" "$SRC/$dir"; fi
    done
  fi
  rm -rf "$trash"
}

# Sets the step output "status": "finished", or "running" when the time was up
# and the next job has to carry on.
build() {
  local stop=$(( ${JOB_START:?} + ${BUILD_MINUTES:?} * 60 )) pid
  export DEPOT_TOOLS_UPDATE=0 NINJA_STATUS="[%p %f/%t %e] "
  if (( $(date +%s) + 600 > stop )); then
    echo "No time left to build in this job."
    echo "status=running" >> "$GITHUB_OUTPUT"
    return
  fi
  { "$NINJA" -C "$OUT" "${PATCHED[@]}" && "$NINJA" -C "$OUT" "${TARGETS[@]}"; } &
  pid=$!
  while kill -0 "$pid" 2> /dev/null; do
    if (( $(date +%s) >= stop )); then
      echo "Time is up, the next job carries on."
      kill "$pid" 2> /dev/null || true
      stop_compilers
      wait "$pid" || true
      echo "status=running" >> "$GITHUB_OUTPUT"
      return
    fi
    sleep 10
  done
  wait "$pid" || fail "The build failed; the first error is above."
  echo "status=finished" >> "$GITHUB_OUTPUT"
}

# Git Bash's kill does not reach native programs, which would go on writing to
# the tree while it is packed. Steps cut short run again in the next job.
stop_compilers() {
  local image
  taskkill //F //T //IM ninja.exe > /dev/null 2>&1 || true
  for image in clang-cl.exe lld-link.exe rustc.exe; do
    taskkill //F //IM "$image" > /dev/null 2>&1 || true
  done
  sleep 5
}

package() {
  local codec distrib="$WORK/distrib" name="cef_binary_${CEF_VERSION}_windows64_minimal.tar.bz2"
  export DEPOT_TOOLS_UPDATE=0
  for codec in "${CODECS[@]}"; do
    [[ -n "$(find "$OUT/obj/third_party/ffmpeg" -name "$codec.obj" -print -quit)" ]] ||
      fail "FFmpeg was built without $codec."
  done
  rm -rf "$distrib" "$RELEASE"
  mkdir -p "$distrib" "$RELEASE"
  (cd "$SRC/cef/tools" && CEF_ARCHIVE_FORMAT=tar.bz2 python make_distrib.py --output-dir="$distrib" \
    --ninja-build --x64-build --minimal --no-symbols --no-docs)
  [[ -f "$distrib/$name" ]] || fail "make_distrib.py did not make $name, but: $(ls "$distrib")"
  python "$ROOT/scripts/layout.py" "$distrib/$name" "$ROOT/patches" "$RELEASE/orbit-cef-${CEF_VERSION%%+*}-windows64.tar.bz2"
  cp "$OUT/args.gn" "$RELEASE/args.gn.txt"
  cp "$ROOT/LICENSES/GPL-3.0.txt" "$RELEASE/" # the patches' licence goes with the binary
  (cd "$RELEASE" && sha256sum -- * > SHA256SUMS && cat SHA256SUMS)
}

# ---------------------------------------------------------------------------
# From job to job

# Each file is deleted once packed, so that the tree and its archive never
# need the disk at once. Parts of 1 GB; zstd writes a file rather than a pipe,
# which is twice as fast in Git Bash.
save() {
  local whole="$STATE/cef.tar.zst"
  rm -rf "$STATE"
  mkdir -p "$STATE"
  tar -C "$(dirname "$WORK")" --remove-files -cf - "$(basename "$WORK")" | zstd -q -T0 -10 --long=27 -o "$whole"
  split -b 1024m "$whole" "$whole.part-"
  rm "$whole"
  (cd "$STATE" && sha256sum cef.tar.zst.part-* > SHA256SUMS)
  du -sh "$STATE"
}

restore() {
  local whole="$STATE/cef.tar.zst" parent part errors="$JOB_TEMP/tar-errors.txt" rc=0
  parent="$(dirname "$WORK")"
  (cd "$STATE" && sha256sum --quiet -c SHA256SUMS) || fail "The tree of the job before is damaged."
  for part in "$whole".part-*; do
    cat "$part" >> "$whole"
    rm "$part"
  done
  zstd -d -q --long=27 -c "$whole" | tar -C "$parent" -xf - 2> "$errors" || rc=$?
  cat "$errors" >&2
  rm "$whole"
  (( rc == 0 )) || mend_links "$errors" "$parent" || fail "Could not unpack the tree (tar: $rc)."
  [[ -f "$OUT/build.ninja" ]] || fail "The unpacked tree has no $OUT."
}

# Git Bash's tar makes a link by copying its target, and fails when the target
# comes later in the archive. Makes those again; anything else is an error.
mend_links() {
  local line link target pattern="^tar: (.+): Cannot create symlink to '(.+)': No such file or directory$"
  if grep -qEv "Cannot create symlink to|Exiting with failure status" "$1"; then return 1; fi
  while IFS= read -r line; do
    [[ $line =~ $pattern ]] || continue
    link="$2/${BASH_REMATCH[1]}"
    target="${BASH_REMATCH[2]}"
    if [[ -e "$(dirname "$link")/$target" ]]; then
      rm -rf "$link"
      cp -R "$(dirname "$link")/$target" "$link"
    else
      echo "Skipped ${BASH_REMATCH[1]}: its target is not in the tree."
    fi
  done < "$1"
}

# ---------------------------------------------------------------------------

main() {
  case "${1:-}" in
    check-patches) check_patches ;;
    prepare | fetch | build | package | save | restore)
      [[ "${GITHUB_ACTIONS:-}" == true ]] || fail "$1 is only for GitHub's runners: it deletes toolsets and stops compilers."
      export PATH="$WORK/depot_tools:$PATH"
      "$1"
      ;;
    *) fail "usage: $0 check-patches|prepare|fetch|build|package|save|restore" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
