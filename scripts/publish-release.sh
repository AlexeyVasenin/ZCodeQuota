#!/bin/bash
# Публикация релиза ZCode Quota: Release-сборка → zip → подпись EdDSA →
# appcast.xml → GitHub Release (если доступен gh) — иначе точные ручные шаги.
#
# Использование:
#   scripts/publish-release.sh v1.1
#
# Требования:
#   - Xcode; tools/sparkle/sign_update из официального дистрибутива Sparkle;
#   - закрытый ключ EdDSA уже в login Keychain (однократный запуск
#     tools/sparkle/generate_keys — см. README, «Публикация релизов»);
#   - REPO="owner/repo" в окружении либо origin-remote на GitHub.
#
# Скрипт никогда не читает и не печатает закрытый ключ: sign_update берёт его
# из Keychain сам (Keychain может спросить разрешение — это ожидаемо), в
# выходе только публичная подпись и длина файла.

set -euo pipefail

die() { printf 'ошибка: %s\n' "$*" >&2; exit 1; }

TAG="${1:-}"
if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  die "укажите тег версии, например: scripts/publish-release.sh v1.1"
fi
VERSION="${TAG#v}"
BUILD="$(date -u +%Y%m%d%H%M)"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIGN_UPDATE="$REPO_ROOT/tools/sparkle/sign_update"
if [[ ! -x "$SIGN_UPDATE" ]]; then
  die "нет tools/sparkle/sign_update — положите generate_keys и sign_update из Sparkle-2.11.1.tar.xz"
fi

REPO="${REPO:-}"
if [[ -z "$REPO" ]]; then
  origin="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null || true)"
  if [[ "$origin" =~ github\.com[:/]([^/]+)/([^/.]+)(\.git)?$ ]]; then
    REPO="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  fi
fi
if [[ ! "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  die "репозиторий не определён: экспортируйте REPO=owner/repo или настройте origin-remote"
fi

FEED="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$REPO_ROOT/Zcode Quota/Info.plist" 2>/dev/null || true)"
if [[ "$FEED" == *PLACEHOLDER* ]]; then
  die "SUFeedURL в «Zcode Quota/Info.plist» ещё содержит PLACEHOLDER — впишите реальный owner/repo"
fi
if [[ "$FEED" != *"/$REPO/"* ]]; then
  die "SUFeedURL ($FEED) не совпадает с репозиторием $REPO — приложение будет смотреть не туда"
fi

OUT="$REPO_ROOT/.build-publish"
LOG="$OUT/build.log"
mkdir -p "$OUT"

echo "==> Публикация $TAG (версия $VERSION, сборка $BUILD) → $REPO"

echo "==> Release-сборка (лог: $LOG)"
if ! xcodebuild \
  -project "$REPO_ROOT/Zcode Quota.xcodeproj" \
  -scheme "Zcode Quota" \
  -configuration Release \
  -derivedDataPath "$REPO_ROOT/.build-release" \
  -destination platform=macOS,arch=arm64 \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD" \
  clean build >"$LOG" 2>&1; then
  tail -n 40 "$LOG" >&2
  die "сборка не удалась — последние строки лога выше"
fi

APP="$REPO_ROOT/.build-release/Build/Products/Release/ZCode Quota.app"
if [[ ! -d "$APP" ]]; then
  die "сборка не дала $APP"
fi
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
if [[ "$BUILT_VERSION" != "$VERSION" || "$BUILT_BUILD" != "$BUILD" ]]; then
  die "версия в собранном plist ($BUILT_VERSION / $BUILT_BUILD) не совпадает с запрошенной ($VERSION / $BUILD)"
fi

echo "==> Архивация (ditto)"
ZIP="$OUT/ZCode-Quota-$TAG.zip"
ditto -c -k --keepParent "$APP" "$ZIP"
LENGTH="$(stat -f %z "$ZIP")"

echo "==> Подпись EdDSA (Keychain может спросить разрешение)"
# sign_update печатает одну атрибутную строку:
#   sparkle:edSignature="…" length="…"   — извлекаем значения из кавычек.
SIG_OUT="$("$SIGN_UPDATE" "$ZIP")"
ED_SIG="$(printf '%s\n' "$SIG_OUT" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
SIG_LEN="$(printf '%s\n' "$SIG_OUT" | sed -n 's/.*[[:space:]]length="\([0-9]*\)".*/\1/p')"
if [[ -z "$ED_SIG" || -z "$SIG_LEN" || "$SIG_LEN" != "$LENGTH" ]]; then
  die "sign_update вернул неожиданные данные; проверьте, что закрытый ключ лежит в login Keychain"
fi

PUBDATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
APPCAST="$OUT/appcast.xml"
ENCLOSURE_URL="https://github.com/$REPO/releases/download/$TAG/ZCode-Quota-$TAG.zip"
cat >"$APPCAST" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>ZCode Quota</title>
    <link>https://github.com/$REPO/releases</link>
    <description>Релизы ZCode Quota</description>
    <item>
      <title>Version $VERSION</title>
      <pubDate>$PUBDATE</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <enclosure
        url="$ENCLOSURE_URL"
        sparkle:edSignature="$ED_SIG"
        length="$LENGTH"
        type="application/zip"
      />
    </item>
  </channel>
</rss>
XML

echo "==> Артефакты готовы:"
echo "    $ZIP"
echo "    $APPCAST"

if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  echo "==> Создание GitHub Release $TAG"
  gh release create "$TAG" "$ZIP" "$APPCAST" \
    --repo "$REPO" \
    --title "ZCode Quota $TAG" \
    --notes "ZCode Quota $VERSION (сборка $BUILD). Уже установленное приложение увидит релиз через Settings ▸ Updates ▸ Check for Updates Now — оно проверит подпись EdDSA и попросит подтверждение перед установкой."
  echo "==> Готово: https://github.com/$REPO/releases/tag/$TAG"
else
  echo "==> gh не найден или не аутентифицирован — опубликуйте вручную:"
  echo "    1. https://github.com/$REPO/releases/new — тег $TAG."
  echo "    2. Приложите оба файла (имена не менять):"
  echo "       $ZIP"
  echo "       $APPCAST — файл должен остаться с именем appcast.xml."
  echo "    3. Опубликуйте релиз; установленное приложение увидит его через appcast."
fi
