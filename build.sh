#!/bin/zsh
# Compila o app e instala em /Applications. Sem dependências além do swiftc.
# Depois de recompilar, a assinatura ad hoc muda e o macOS pode pedir de novo
# a permissão de Bluetooth.
set -euo pipefail

ROOT="${0:A:h}"
BUILD="$ROOT/build"
APP="$BUILD/Etiquetadora.app"
DEST="${1:-/Applications}"

rm -rf "$BUILD"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$BUILD/AppIcon.iconset"

echo "== ícone"
swiftc -swift-version 5 -o "$BUILD/makeicon" "$ROOT/tools/MakeIcon.swift"
"$BUILD/makeicon" "$BUILD/AppIcon.iconset"
iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" "$BUILD/AppIcon.iconset"

echo "== compilando"
swiftc -O -swift-version 5 -target arm64-apple-macos13.0 \
    -o "$APP/Contents/MacOS/Etiquetadora" "$ROOT"/Sources/*.swift

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "== assinando (ad hoc)"
codesign --force --sign - --identifier local.cleoir.etiquetashopee "$APP"
codesign --verify --strict "$APP"

echo "== instalando em $DEST"
rm -rf "$DEST/Etiquetadora.app"
ditto "$APP" "$DEST/Etiquetadora.app"
echo "pronto: $DEST/Etiquetadora.app"
