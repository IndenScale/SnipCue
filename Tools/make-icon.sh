#!/bin/zsh
set -e
cd "${0:A:h}/.."
mkdir -p Resources build/AppIcon.iconset
swift Tools/make-icon.swift build/AppIcon.iconset/icon_512x512@2x.png
for dimension in 16 32 128 256 512; do
  sips -z $dimension $dimension build/AppIcon.iconset/icon_512x512@2x.png --out build/AppIcon.iconset/icon_${dimension}x${dimension}.png >/dev/null
done
for dimension in 16 32 128 256; do
  twice=$((dimension * 2))
  sips -z $twice $twice build/AppIcon.iconset/icon_512x512@2x.png --out build/AppIcon.iconset/icon_${dimension}x${dimension}@2x.png >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
