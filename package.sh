#!/bin/zsh
# Builds Cimu.app, then wraps it in an installer package: build/Cimu-<version>.pkg.
# The package installs to /Applications and starts Cimu when done.
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
STAGE=build/pkgroot
rm -rf "$STAGE" && mkdir -p "$STAGE"
ditto build/Cimu.app "$STAGE/Cimu.app"
# Always install to /Applications, even if another copy of the app exists elsewhere.
pkgbuild --analyze --root "$STAGE" build/component.plist >/dev/null
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" build/component.plist
pkgbuild --root "$STAGE" --component-plist build/component.plist --scripts Packaging/scripts \
  --identifier local.lyricsbar.pkg --version "$VERSION" --install-location /Applications \
  build/Cimu-component.pkg >/dev/null
sed "s/VERSION/$VERSION/" Packaging/distribution.xml > build/distribution.xml
productbuild --distribution build/distribution.xml --package-path build "build/Cimu-$VERSION.pkg" >/dev/null
rm -rf "$STAGE" build/component.plist build/Cimu-component.pkg build/distribution.xml
echo "Packaged $PWD/build/Cimu-$VERSION.pkg"
