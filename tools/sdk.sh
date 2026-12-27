#!/bin/sh
# Prints the folder of an iPhoneOS SDK: tools/sdk.sh <version> <folder for downloads>
# Looks in ~/theos/sdks, ~/sdks and that folder. If it is in none of them, it is downloaded, at a fixed revision.
#   26.5  for the app: Liquid Glass needs an iOS 26 SDK. Not a newer one, because SwiftUI has macros since iOS 27,
#         and their compiler plugins come only with Xcode.
#   16.5  for the parts in gpu/, which bring what they need of newer systems with them
set -eu
V=$1; TO=$2
for d in "$HOME/theos/sdks" "$HOME/sdks" "$TO"; do
  [ -f "$d/iPhoneOS$V.sdk/SDKSettings.json" ] && { echo "$d/iPhoneOS$V.sdk"; exit; }
done
case $V in
  26.5) R=xybp888/iOS-SDKs C=e006ed40fc54e646622695c057bf430cc4babd57 ;;
  16.5) R=theos/sdks C=0222fd5413cf4b9af096f37b4621afa2688572f7 ;;
  *) echo "no source for the iPhoneOS $V SDK" >&2; exit 1 ;;
esac
echo "fetching the iPhoneOS $V SDK (github.com/$R)" >&2
T="$TO/sdk-download"; rm -rf "$T"; mkdir -p "$T"
git -C "$T" init -q
git -C "$T" sparse-checkout set --no-cone "/iPhoneOS$V.sdk/"
git -C "$T" fetch -q --depth 1 --filter=blob:none "https://github.com/$R.git" "$C"
git -C "$T" -c advice.detachedHead=false checkout -q FETCH_HEAD
mv "$T/iPhoneOS$V.sdk" "$TO/"; rm -rf "$T"
echo "$TO/iPhoneOS$V.sdk"
