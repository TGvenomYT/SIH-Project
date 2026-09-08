#!/usr/bin/env bash
# Preflight for any APK about to be published.
#
# Exists because both apps once shipped pointing at http://100.100.35.38:8005,
# a Tailscale-only address. Off the tailnet the police app failed at signup
# with a SocketException, and the victim app did not start at all - its
# main() awaited an anonymous sign-in before runApp(). Neither failure was
# visible from the build output, only from a phone that was not on the
# tailnet. This makes it visible from the build output.
#
# It also once shipped the officer app with no INTERNET permission at all:
# Flutter's debug/ and profile/ manifests inject INTERNET for you, so a
# release build with an incomplete main manifest is offline on a real phone
# while working perfectly under `flutter run`.
#
# Usage: ./verify-apk.sh <path-to-apk> [...]
set -uo pipefail

EXPECTED_URL="https://safesphere.me"
fail=0

for apk in "$@"; do
  echo "── $(basename "$apk")"
  if [ ! -f "$apk" ]; then echo "   MISSING FILE"; fail=1; continue; fi

  # The two apps bundle their env at different paths - victim-app declares
  # `.env` in pubspec, police-app declares `assets/.env`. Check both.
  env_txt="$(unzip -p "$apk" assets/flutter_assets/.env 2>/dev/null)"
  [ -z "$env_txt" ] && env_txt="$(unzip -p "$apk" assets/flutter_assets/assets/.env 2>/dev/null)"

  if [ -z "$env_txt" ]; then echo "   FAIL: no bundled .env found"; fail=1; continue; fi

  url="$(printf '%s\n' "$env_txt" | grep '^SUPABASE_URL=' | cut -d= -f2- | tr -d '\r')"
  if [ "$url" = "$EXPECTED_URL" ]; then
    echo "   ok   SUPABASE_URL=$url"
  else
    echo "   FAIL SUPABASE_URL=$url (expected $EXPECTED_URL)"; fail=1
  fi

  # Any RFC1918 / CGNAT / tailnet literal is unreachable for a real user.
  if printf '%s\n' "$env_txt" | grep -qE '://(100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|localhost|127\.)'; then
    echo "   FAIL private/tailnet address in bundled env"; fail=1
  fi

  # Without android.permission.INTERNET, Android denies the app the network
  # sandbox and every lookup fails with "Failed host lookup ... errno = 7".
  # Read it from the built APK, not the manifest source: only the *merged*
  # release manifest is authoritative.
  perms=""
  aapt2="$(ls -1 "$HOME"/Library/Android/sdk/build-tools/*/aapt2 2>/dev/null | tail -1)"
  if [ -n "$aapt2" ]; then
    perms="$("$aapt2" dump permissions "$apk" 2>/dev/null)"
  else
    # No SDK on this machine - the binary manifest's string pool still
    # contains the permission name verbatim, so a raw grep is a valid check.
    perms="$(unzip -p "$apk" AndroidManifest.xml 2>/dev/null | strings)"
  fi
  if printf '%s\n' "$perms" | grep -q 'android.permission.INTERNET'; then
    echo "   ok   INTERNET permission present"
  else
    echo "   FAIL no android.permission.INTERNET - the app cannot open a socket"; fail=1
  fi

  # A debug APK is roughly 4x a release one and must never be published.
  bytes=$(stat -f%z "$apk" 2>/dev/null || stat -c%s "$apk")
  mb=$(( bytes / 1048576 ))
  if [ "$mb" -gt 100 ]; then
    echo "   FAIL ${mb}MB - that is a debug build, publish a --release build"; fail=1
  else
    echo "   ok   ${mb}MB (release-sized)"
  fi
done

[ "$fail" -eq 0 ] && echo && echo "All APKs OK to publish." || { echo; echo "REFUSING: fix the above before publishing."; }
exit $fail
