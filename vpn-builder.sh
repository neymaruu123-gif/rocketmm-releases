#!/usr/bin/env bash
# =============================================================================
#  VPN app builder (RocketMM engine) — all-in-one for macOS (also works on Linux
#  with an Android SDK / JDK 17 / Go already installed, e.g. CI).
#
#  What it does:
#    1. installs the build tools (JDK 17, Go, Android SDK) with Homebrew
#    2. downloads/updates the app source (private GitHub repo, via `gh`)
#    3. asks for your brand (name, logo, backend, Telegram) — saved for next time
#    4. creates the signing key (once per brand — BACK IT UP)
#    5. builds the signed release APK
#    6. optionally publishes it to a public GitHub repo so apps get the in-app update popup
#
#  Usage:   bash vpn-builder.sh                 (new brand or pick an existing one)
#           bash vpn-builder.sh "Thunder VPN"   (rebuild that brand with its saved settings)
#  Brands live in ~/VPNBuilder/<brand>/  (settings, signing key, APKs).
#  Compatible with macOS's bash 3.2.
# =============================================================================
set -euo pipefail

REPO="${VPN_REPO:-neymaruu123-gif/GreenVPN}"
BRANCH="${VPN_BRANCH:-ui/connect-page}"
HOME_DIR="${VPN_BUILDER_HOME:-$HOME/VPNBuilder}"
SRC="$HOME_DIR/source"
DEFAULT_BACKEND="https://yethiha101.dpdns.org"
DEFAULT_KEY="4PBtsHiTK/11J++++78D2Ts8AQvcIH2p4JKy2qDDXeI="   # public key of the default backend
OS="$(uname -s)"

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
ok()   { printf '\033[32m✔ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1;35m==> %s\033[0m\n' "$*"; }
ask() { # ask VAR "Question" "default"
  local __v="$1" __q="$2" __d="${3:-}" __a
  if [ -n "$__d" ]; then read -r -p "$__q [$__d]: " __a; else read -r -p "$__q: " __a; fi
  [ -z "$__a" ] && __a="$__d"
  eval "$__v=\$__a"
}
slugify() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed 's/^-*//; s/-*$//'; }

# ----------------------------------------------------------------------------- 1. tools
setup_tools() {
  step "1/6  Build tools"
  if [ "$OS" = "Darwin" ]; then
    command -v brew >/dev/null || die "Homebrew is not installed. Install it first:  /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\""
    local pkgs="" p
    for p in openjdk@17 go gh git jq; do brew list --versions "$p" >/dev/null 2>&1 || pkgs="$pkgs $p"; done
    [ -n "$pkgs" ] && { bold "Installing:$pkgs"; brew install $pkgs; }
    brew list --cask android-commandlinetools >/dev/null 2>&1 || brew install --cask android-commandlinetools
    export JAVA_HOME="$(brew --prefix openjdk@17)/libexec/openjdk.jdk/Contents/Home"
    export ANDROID_HOME="$(brew --prefix)/share/android-commandlinetools"
    export PATH="$JAVA_HOME/bin:$(brew --prefix go)/bin:$PATH"
    local sdkm="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
    [ -x "$sdkm" ] || sdkm="$(command -v sdkmanager)"
    if [ ! -d "$ANDROID_HOME/platforms/android-36" ] || [ ! -d "$ANDROID_HOME/build-tools/36.0.0" ]; then
      bold "Installing Android SDK 36 (one time, ~1 GB)…"
      yes | "$sdkm" --sdk_root="$ANDROID_HOME" --licenses >/dev/null 2>&1 || true
      "$sdkm" --sdk_root="$ANDROID_HOME" "platforms;android-36" "build-tools;36.0.0" "platform-tools" >/dev/null
    fi
  else
    : "${ANDROID_HOME:=${ANDROID_SDK_ROOT:-}}"
    [ -n "$ANDROID_HOME" ] || die "Set ANDROID_HOME to your Android SDK"
    export ANDROID_HOME
  fi
  export GOTOOLCHAIN=auto
  command -v java >/dev/null || die "Java 17 not found"
  command -v go >/dev/null || die "Go not found"
  command -v keytool >/dev/null || die "keytool (JDK) not found"
  ok "Java $(java -version 2>&1 | head -1 | cut -d'"' -f2), $(go version | cut -d' ' -f3), Android SDK at $ANDROID_HOME"
}

# ----------------------------------------------------------------------------- 2. source
get_source() {
  step "2/6  App source ($REPO, $BRANCH)"
  mkdir -p "$HOME_DIR"
  if [ -n "${VPN_SOURCE_DIR:-}" ]; then SRC="$VPN_SOURCE_DIR"; ok "Using $SRC"; return; fi
  if [ -d "$SRC/.git" ]; then
    git -C "$SRC" fetch -q origin "$BRANCH"
    git -C "$SRC" checkout -q -B "$BRANCH" "origin/$BRANCH"
    git -C "$SRC" reset -q --hard "origin/$BRANCH"
  else
    command -v gh >/dev/null || die "GitHub CLI (gh) missing"
    gh auth status >/dev/null 2>&1 || die "Log in to GitHub first:  gh auth login"
    gh repo clone "$REPO" "$SRC" -- -q -b "$BRANCH" || die "Could not download $REPO (is this GitHub account allowed to see it?)"
  fi
  git -C "$SRC" clean -qfd   # drop the previous brand's files (keeps build caches)
  ok "Source at $(git -C "$SRC" log -1 --format='%h %s' | cut -c1-70)"
}

# ----------------------------------------------------------------------------- 3. brand
choose_brand() {
  step "3/6  Brand"
  local name="${1:-}"
  if [ -z "$name" ] && [ -d "$HOME_DIR/brands" ] && [ -n "$(ls -A "$HOME_DIR/brands" 2>/dev/null)" ]; then
    echo "Saved brands:"; ls -1 "$HOME_DIR/brands" | sed 's/^/  - /'
    ask name "Brand name to rebuild, or a NEW name" ""
  fi
  [ -z "$name" ] && ask name "App name (e.g. Thunder VPN)" ""
  [ -n "$name" ] || die "An app name is needed"
  SLUG="$(slugify "$name")"
  BRAND_DIR="$HOME_DIR/brands/$SLUG"
  if [ ! -f "$BRAND_DIR/brand.conf" ]; then  # saved under another folder name? match the saved app name
    local c n
    for c in "$HOME_DIR"/brands/*/brand.conf; do
      [ -f "$c" ] || continue
      n="$( . "$c"; printf '%s' "$APP_NAME")"
      if [ "$(slugify "$n")" = "$SLUG" ]; then BRAND_DIR="$(dirname "$c")"; SLUG="$(basename "$BRAND_DIR")"; break; fi
    done
  fi
  CONF="$BRAND_DIR/brand.conf"
  mkdir -p "$BRAND_DIR/out"
  if [ -f "$CONF" ]; then
    local env_style="${UI_STYLE:-}" env_layout="${HOME_LAYOUT:-}"
    # shellcheck disable=SC1090
    . "$CONF"
    [ -n "$env_style" ] && UI_STYLE="$env_style"   # UI_STYLE=clean bash vpn-builder.sh <brand>
    [ -n "$env_layout" ] && HOME_LAYOUT="$env_layout"   # HOME_LAYOUT=classic bash vpn-builder.sh <brand>
    bold "Using saved settings for \"$APP_NAME\" ($CONF)"
    local again; ask again "Change any settings? (y/N)" "N"
    case "$again" in y|Y) edit_brand "$APP_NAME" ;; esac
  else
    edit_brand "$name"
  fi
}

edit_brand() {
  APP_NAME="$1"
  ask APP_NAME "App name" "$APP_NAME"
  local guess; guess="com.$(printf '%s' "$SLUG" | tr -d '-' | cut -c1-20).vpn"
  ask APP_ID "Package id (unique, never change it later)" "${APP_ID:-$guess}"
  printf '%s' "$APP_ID" | grep -Eq '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$' || die "Package id must look like com.brand.vpn (lowercase)"
  ask LOGO "Logo PNG (drag the file here; empty = keep the rocket)" "${LOGO:-}"
  LOGO="$(printf '%s' "$LOGO" | sed "s/^'//; s/'$//; s/\\\\ / /g")"
  if [ -n "$LOGO" ]; then
    [ -f "$LOGO" ] || die "Logo file not found: $LOGO"
    ask LOGO_STYLE "Logo style: 1 = logo on a colour background, 2 = logo fills the whole icon" "${LOGO_STYLE:-1}"
    ask ICON_BG "Icon background colour (hex)" "${ICON_BG:-#2E1065}"
  fi
  ask BACKEND_URL "Backend / dashboard URL" "${BACKEND_URL:-$DEFAULT_BACKEND}"
  BACKEND_URL="${BACKEND_URL%/}"
  ask VIP_URL "Telegram link for buying VIP" "${VIP_URL:-https://t.me/}"
  ask UI_STYLE "Design: neon (dark purple) or clean (white / blue)" "${UI_STYLE:-clean}"
  [ "$UI_STYLE" = "neon" ] || UI_STYLE=clean
  ask HOME_LAYOUT "Home screen: tunnel (speed graph, network + server cards, START button, bottom bar) or classic" "${HOME_LAYOUT:-tunnel}"
  [ "$HOME_LAYOUT" = "classic" ] || HOME_LAYOUT=tunnel
  ask PUBLISH "Publish updates to GitHub (in-app update popup)? (y/n)" "${PUBLISH:-y}"
  if [ "$PUBLISH" = "y" ] || [ "$PUBLISH" = "Y" ]; then
    ask RELEASE_REPO "Public GitHub repo for releases" "${RELEASE_REPO:-$SLUG-releases}"
  fi
  VERSION_NAME="${VERSION_NAME:-1.0.0}"
  ask VERSION_NAME "Version name" "$VERSION_NAME"
  BUILD_NO="${BUILD_NO:-0}"
  save_conf
}

save_conf() {
  {
    printf 'APP_NAME=%q\nAPP_ID=%q\nLOGO=%q\nLOGO_STYLE=%q\nICON_BG=%q\n' "$APP_NAME" "$APP_ID" "${LOGO:-}" "${LOGO_STYLE:-1}" "${ICON_BG:-#2E1065}"
    printf 'BACKEND_URL=%q\nVIP_URL=%q\nPUBLISH=%q\nRELEASE_REPO=%q\nVERSION_NAME=%q\nBUILD_NO=%q\n' \
      "$BACKEND_URL" "$VIP_URL" "${PUBLISH:-n}" "${RELEASE_REPO:-}" "$VERSION_NAME" "$BUILD_NO"
    printf 'UI_STYLE=%q\nHOME_LAYOUT=%q\n' "${UI_STYLE:-neon}" "${HOME_LAYOUT:-tunnel}"
  } > "$CONF"
}

# ----------------------------------------------------------------------------- 4. key
signing_key() {
  step "4/6  Signing key"
  KEYSTORE="$BRAND_DIR/release.p12"
  if [ ! -f "$KEYSTORE" ]; then
    local pass; pass="BR$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
    keytool -genkeypair -keystore "$KEYSTORE" -storetype PKCS12 -alias app -keyalg EC -groupname secp256r1 \
      -validity 10000 -dname "CN=$APP_NAME" -storepass "$pass" -keypass "$pass" >/dev/null 2>&1
    printf '%s\n' "$pass" > "$BRAND_DIR/release.password"
    chmod 600 "$KEYSTORE" "$BRAND_DIR/release.password"
    warn "NEW signing key: $KEYSTORE (password in release.password)."
    warn "BACK UP BOTH FILES NOW (e.g. Google Drive). Without them you can never update this app again."
  else
    ok "Using $KEYSTORE"
  fi
  KEYPASS="$(cat "$BRAND_DIR/release.password")"
}

# ----------------------------------------------------------------------------- 5. build
apply_brand() {
  local res="$SRC/android/app/src/main/res"
  if [ -n "${LOGO:-}" ]; then
    mkdir -p "$res/drawable-nodpi"
    rm -f "$res/drawable/brand_logo.xml"
    if command -v sips >/dev/null; then sips -s format png -Z 512 "$LOGO" --out "$res/drawable-nodpi/brand_logo.png" >/dev/null
    else cp "$LOGO" "$res/drawable-nodpi/brand_logo.png"; fi
    local inset="20%"; [ "${LOGO_STYLE:-1}" = "2" ] && inset="0%"
    cat > "$res/drawable/ic_launcher_foreground.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<inset xmlns:android="http://schemas.android.com/apk/res/android" android:drawable="@drawable/brand_logo" android:inset="$inset" />
EOF
    cat > "$res/drawable/ic_launcher_background.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<shape xmlns:android="http://schemas.android.com/apk/res/android" android:shape="rectangle">
    <solid android:color="${ICON_BG:-#2E1065}" />
</shape>
EOF
    BRAND_LOGO=true
  else
    BRAND_LOGO=false
  fi
  printf 'storeFile=%s\nstorePassword=%s\nkeyAlias=app\nkeyPassword=%s\n' "$KEYSTORE" "$KEYPASS" "$KEYPASS" > "$SRC/android/keystore.properties"
  printf 'sdk.dir=%s\n' "$ANDROID_HOME" > "$SRC/android/local.properties"
}

manifest_key() {
  local k
  local j
  j="$(curl -fsS --max-time 15 "$BACKEND_URL/api/v1/servers/signing-key" 2>/dev/null || true)"
  # while the panel changes keys it lists several ("publicKeys"); the app must trust all of them
  k="$(printf '%s' "$j" | sed -n 's/.*"publicKeys":\[\([^]]*\)\].*/\1/p' | tr -d '" ')"
  [ -n "$k" ] || k="$(printf '%s' "$j" | sed -n 's/.*"publicKey":"\([^"]*\)".*/\1/p')"
  if [ -z "$k" ] && [ "$BACKEND_URL" = "$DEFAULT_BACKEND" ]; then k="$DEFAULT_KEY"; fi
  if [ -z "$k" ]; then
    warn "Could not read the server-list signing key from $BACKEND_URL (update the backend, or paste it:"
    warn "dashboard → Publish page shows it, or ask Claude)."
    ask k "Manifest public key (base64)" ""
  fi
  [ -n "$k" ] || die "The app needs the backend's public key to trust its server list"
  MANIFEST_KEY="$k"
}

build_apk() {
  step "5/6  Building $APP_NAME"
  manifest_key
  BUILD_NO=$((BUILD_NO + 1))
  # the version code must be higher than the one on the phones, or Android refuses the update:
  # VERSION_CODE=1004 bash vpn-builder.sh <brand>   (and VERSION=1.0.3 to set the shown version)
  if [ -n "${VERSION_CODE:-}" ] && [ "$VERSION_CODE" -gt $((1000 + BUILD_NO)) ] 2>/dev/null; then BUILD_NO=$((VERSION_CODE - 1000)); fi
  [ -n "${VERSION:-}" ] && VERSION_NAME="$VERSION"
  save_conf
  local code=$((1000 + BUILD_NO))
  UPDATE_URL=""; MIRROR_URLS=""
  local play=""; [ "${CHANNEL:-}" = "play" ] && play=1
  if [ -z "$play" ] && { [ "${PUBLISH:-n}" = "y" ] || [ "${PUBLISH:-n}" = "Y" ]; }; then
    GH_USER="$(gh api user -q .login)"
    UPDATE_URL="https://raw.githubusercontent.com/$GH_USER/$RELEASE_REPO/main/latest.json"
    # signed free server list kept in the release repo by its mirror workflow; the app reads it when the panel is down
    MIRROR_URLS="https://raw.githubusercontent.com/$GH_USER/$RELEASE_REPO/main/servers-free.json,https://cdn.jsdelivr.net/gh/$GH_USER/$RELEASE_REPO@main/servers-free.json"
  fi
  apply_brand
  # CHANNEL=play: Google Play bundle (.aab) — no self-update, no purchase links, no VPN Share, Play servers only
  (cd "$SRC/android" && ./gradlew --no-daemon --console=plain ":app:$([ -n "$play" ] && echo bundleRelease || echo assembleRelease)" \
      -Pchannel="${CHANNEL:-github}" -PappId="$APP_ID" -PappName="$APP_NAME" -PbrandLogo="$BRAND_LOGO" -PuiStyle="${UI_STYLE:-neon}" -PhomeLayout="${HOME_LAYOUT:-tunnel}" \
      -PbackendUrl="$BACKEND_URL" -PmanifestPublicKey="$MANIFEST_KEY" -PvipContactUrl="$VIP_URL" \
      -PupdateUrl="$UPDATE_URL" -PmirrorUrls="$MIRROR_URLS" -PversionNameOverride="$VERSION_NAME" -PversionCodeOverride="$code")
  rm -f "$SRC/android/keystore.properties"
  CODE="$code"
  if [ -n "$play" ]; then
    AAB="$BRAND_DIR/out/$(printf '%s' "$APP_NAME" | tr -cd 'A-Za-z0-9')-$VERSION_NAME-$code-play.aab"
    cp "$SRC/android/app/build/outputs/bundle/release/app-release.aab" "$AAB"
    ok "Google Play bundle: $AAB ($(du -h "$AAB" | cut -f1))"
    return
  fi
  APK_NAME="$(printf '%s' "$APP_NAME" | tr -cd 'A-Za-z0-9')-$VERSION_NAME-$code.apk"
  APK="$BRAND_DIR/out/$APK_NAME"
  cp "$SRC/android/app/build/outputs/apk/release/app-release.apk" "$APK"
  SHA="$(shasum -a 256 "$APK" 2>/dev/null | cut -d' ' -f1 || sha256sum "$APK" | cut -d' ' -f1)"
  CODE="$code"
  ok "APK: $APK ($(du -h "$APK" | cut -f1))"
}

# ----------------------------------------------------------------------------- 6. publish
# git push of the release repo: HTTPS first, then SSH over port 443 (no HTTP request time limit, works on most
# networks). The SSH key is this builder's own (~/.ssh/vpnbuilder_ed25519), added to GitHub once with gh.
push_release_repo() {
  local dir=$1 key="$HOME/.ssh/vpnbuilder_ed25519" ssh_url="${SSH_PUSH_URL:-ssh://git@ssh.github.com:443/$GH_USER/$RELEASE_REPO.git}"
  (cd "$dir" && git push -f -u origin main) && return 0
  warn "HTTPS push failed — trying SSH (port 443)"
  local sshcmd="ssh -i $key -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15 -o ConnectTimeout=20"
  # a key added on an earlier run: just use it (no GitHub permission prompt)
  if [ -z "${SSH_PUSH_URL:-}" ] && [ -f "$key" ] && \
     (cd "$dir" && GIT_SSH_COMMAND="$sshcmd" git push -f "$ssh_url" main:main); then return 0; fi
  if [ -z "${SSH_PUSH_URL:-}" ]; then
    if [ ! -f "$key" ]; then mkdir -p "$HOME/.ssh" && ssh-keygen -q -t ed25519 -N "" -C "vpn-builder" -f "$key" || return 1; fi
    if ! gh ssh-key list 2>/dev/null | grep -q "$(cut -d' ' -f2 "$key.pub")"; then
      local out; out=$(gh ssh-key add "$key.pub" --title "vpn-builder $(hostname -s 2>/dev/null || echo mac)" 2>&1) \
        || printf '%s' "$out" | grep -qi "already" \
        || { warn "GitHub needs one more permission to add the SSH key (a browser code appears once)"; \
             gh auth refresh -h github.com -s admin:public_key && gh ssh-key add "$key.pub" --title "vpn-builder" >/dev/null; } || return 1
    fi
  fi
  (cd "$dir" && GIT_SSH_COMMAND="$sshcmd" git push -f "$ssh_url" main:main) && return 0
  return 1
}

publish() {
  step "6/6  Publish"
  if [ "${PUBLISH:-n}" != "y" ] && [ "${PUBLISH:-n}" != "Y" ]; then ok "Skipped (send the APK file yourself)"; return; fi
  local dir="$BRAND_DIR/releases-repo" url="https://raw.githubusercontent.com/$GH_USER/$RELEASE_REPO/main/$APK_NAME"
  if ! gh repo view "$GH_USER/$RELEASE_REPO" >/dev/null 2>&1; then
    gh repo create "$GH_USER/$RELEASE_REPO" --public -d "$APP_NAME downloads" >/dev/null
    ok "Created public repo $GH_USER/$RELEASE_REPO"
  fi
  if [ -d "$dir/.git" ]; then git -C "$dir" merge --abort >/dev/null 2>&1 || true; git -C "$dir" fetch -q origin 2>/dev/null || true
  else
    rm -rf "$dir"; gh repo clone "$GH_USER/$RELEASE_REPO" "$dir" -- -q 2>/dev/null || { mkdir -p "$dir"; git -C "$dir" init -q -b main; git -C "$dir" remote add origin "https://github.com/$GH_USER/$RELEASE_REPO.git"; }
  fi
  # the server-list mirror (workflow + its copy) lives in the same repo: carry it over from GitHub
  for keep in .github servers-free.json; do (cd "$dir" && git checkout -q origin/main -- "$keep" 2>/dev/null) || true; done
  # keep only the newest version: a fresh one-commit history, so old APKs don't pile up in the repo
  (cd "$dir" && { git branch -D publish-new >/dev/null 2>&1; true; } && git checkout -q --orphan publish-new && git rm -rqf --cached . >/dev/null 2>&1; rm -f ./*.apk .DS_Store) || true
  cp "$APK" "$dir/"
  printf '.DS_Store\n' > "$dir/.gitignore"
  cat > "$dir/latest.json" <<EOF
{
  "versionCode": $CODE,
  "versionName": "$VERSION_NAME ($CODE)",
  "apkUrl": "$url",
  "sha256": "$SHA",
  "notes": "",
  "mandatory": false
}
EOF
  (cd "$dir" && git add -A && git -c user.name="$GH_USER" -c user.email="$GH_USER@users.noreply.github.com" commit -q -m "$APP_NAME $VERSION_NAME ($CODE)" \
    && git branch -q -M main) || die "Could not prepare the release files in $dir"
  if ! push_release_repo "$dir"; then
    # A 36 MB git push can time out behind some VPNs / slow uploads (HTTP 408). Put the APK on a GitHub Release
    # instead (separate upload service) and push only the small latest.json.
    warn "Pushing the APK with git failed — uploading it as a GitHub Release file instead"
    local tag="v$VERSION_NAME-$CODE" try
    for try in 1 2 3; do
      if gh release view "$tag" -R "$GH_USER/$RELEASE_REPO" >/dev/null 2>&1; then
        gh release upload "$tag" "$APK" --clobber -R "$GH_USER/$RELEASE_REPO" && break
      else
        gh release create "$tag" "$APK" -R "$GH_USER/$RELEASE_REPO" --title "$APP_NAME $VERSION_NAME ($CODE)" --notes "" && break
      fi
      warn "Release upload attempt $try failed"; [ "$try" = 3 ] && die "Uploading the APK failed 3 times. Check the internet (try another VPN server), then: PUBLISH_ONLY=1 bash $0 \"$SLUG\""
      sleep 5
    done
    url="https://github.com/$GH_USER/$RELEASE_REPO/releases/download/$tag/$APK_NAME"
    (cd "$dir" && git rm -q --cached "$APK_NAME" && rm -f "$APK_NAME" \
      && sed -i.bak "s#\"apkUrl\": \"[^\"]*\"#\"apkUrl\": \"$url\"#" latest.json && rm -f latest.json.bak \
      && git add -A && git -c user.name="$GH_USER" -c user.email="$GH_USER@users.noreply.github.com" commit -q --amend -m "$APP_NAME $VERSION_NAME ($CODE)") \
      || die "Could not prepare latest.json"
    push_release_repo "$dir" || die "Publishing latest.json failed. Check the internet, then: PUBLISH_ONLY=1 bash $0 \"$SLUG\""
    # keep only the newest release file, like the repo itself
    gh release list -R "$GH_USER/$RELEASE_REPO" --limit 50 --json tagName -q '.[].tagName' 2>/dev/null | while read -r old; do
      [ "$old" = "$tag" ] || gh release delete "$old" -R "$GH_USER/$RELEASE_REPO" --yes --cleanup-tag >/dev/null 2>&1 || true
    done
  fi
  (cd "$dir" && git reflog expire --expire=now --all && git gc -q --prune=now) >/dev/null 2>&1 || true
  # check that GitHub really has the new version (what the apps will read)
  local live
  live="$( { gh api "repos/$GH_USER/$RELEASE_REPO/contents/latest.json?ref=main" -q .content 2>/dev/null | base64 --decode 2>/dev/null | sed -n 's/.*"versionCode": *\([0-9]*\).*/\1/p'; } || true)"
  [ "$live" = "$CODE" ] || die "GitHub still shows version ${live:-none}, not $CODE. Run again: PUBLISH_ONLY=1 bash $0 \"$SLUG\""
  ok "GitHub now offers $VERSION_NAME ($CODE) — apps show the update popup within a few minutes"
  ok "Old versions removed from $RELEASE_REPO (only $VERSION_NAME is kept)"
  ok "Download link:"
  echo "    $url"
}

main() {
  bold "VPN app builder"
  setup_tools
  get_source
  choose_brand "${1:-}"
  if [ "${PUBLISH_ONLY:-}" = "1" ]; then  # publish the APK that was built last, without building again
    CODE=$((1000 + BUILD_NO))
    APK_NAME="$(printf '%s' "$APP_NAME" | tr -cd 'A-Za-z0-9')-$VERSION_NAME-$CODE.apk"; APK="$BRAND_DIR/out/$APK_NAME"
    [ -f "$APK" ] || die "No built APK $APK — build first"
    SHA="$(shasum -a 256 "$APK" 2>/dev/null | cut -d' ' -f1 || sha256sum "$APK" | cut -d' ' -f1)"
    GH_USER="$(gh api user -q .login)"; PUBLISH=y
    publish
    return
  fi
  signing_key
  build_apk
  if [ "${CHANNEL:-}" = "play" ]; then
    echo
    bold "Done: $APP_NAME $VERSION_NAME (build $CODE) for Google Play"
    echo "  Bundle:       $AAB"
    echo "  Upload it in Play Console → Testing → Closed testing → Create release (it is NOT published to GitHub)."
    echo "  Signing key:  $KEYSTORE  (this is your upload key — keep a backup!)"
    return
  fi
  publish
  echo
  bold "Done: $APP_NAME $VERSION_NAME (build $CODE)"
  echo "  APK:          $APK"
  echo "  Settings:     $CONF"
  echo "  Signing key:  $KEYSTORE  (+ release.password)  ← keep a backup!"
  echo "  Rebuild:      bash $0 \"$SLUG\""
}
main "$@"
