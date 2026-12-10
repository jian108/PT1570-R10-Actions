#!/bin/bash
# 两机型共用：feeds update/install + rpcd exec 插件权限/CRLF 归一化。
set -e
LOG="$GITHUB_WORKSPACE/step-feeds.log"
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1
trap '
  rc=$?
  if [ "$rc" -ne 0 ]; then
    sleep 1
    echo "::group::FEEDS STEP FAILED (exit $rc) - last 80 lines"
    tail -n 80 "$LOG"
    echo "::endgroup::"
    last_step=$(grep "^STEP:" "$LOG" | tail -n 1)
    echo "::error::失败前最后进度: ${last_step:-未知}"
    grep -E "fatal:|error:|Error [0-9]|ERROR|No such file|not found|Failed|failed|denied|timed out|refusing" "$LOG" \
      | grep -v "::error::" | tail -n 6 | tr -d "\r" | while IFS= read -r l; do
          echo "::error::${l//%/%25}"
        done
    echo "::error::Update and install feeds 失败 (exit $rc)"
  fi
' EXIT

# PT1570-R10 optionally adds the daeuniverse feed from the workflow checkout.
# It is deliberately absent from H10-CU builds unless that checkout exists.
DAE_FEED="${GITHUB_WORKSPACE:-}/daeuniverse-openwrt-packages"
if [ -d "${DAE_FEED}/honk" ]; then
  if ! grep -q '^src-link daeuniverse ' feeds.conf.default; then
    printf 'src-link daeuniverse %s\n' "${DAE_FEED}" >> feeds.conf.default
  fi
  echo "  enabled local daeuniverse feed: ${DAE_FEED}"
fi

echo "STEP: feeds update -a"
./scripts/feeds update -a
echo "STEP: drop unused video feed"
# PT15xx profiles never use the video feed. Keeping it made `make defconfig`
# emit qt5/qt6 recursive-dependency errors on every build (run#60).
# kenzok8 must stay: luci-theme-argon is required by both profiles.
sed -i 's|^src-git video |#src-git video |' feeds.conf.default
rm -rf feeds/video
echo "STEP: break openwrt-fttr Kconfig recursion"
# feeds/rtl9617c/openwrt-fttr declares config symbols that depend on
# PACKAGE_openwrt-fttr while the package DEPENDS on those same symbols.
# Drop the two conditional kmod/ip-full terms so defconfig stops reporting
# recursive dependencies; the FTTR package itself is not selected by PT15xx.
FTTR_MK="feeds/rtl9617c/openwrt-fttr/fttr/Makefile"
if [ -f "$FTTR_MK" ]; then
  sed -i \
    -e 's|+FTTR_PLATFORM_FIBERHOME_AN4475_G2:kmod-fiberhome-fsl ||g' \
    -e 's|+FTTR_PLATFORM_FIBERHOME_AN4475_G2:ip-full ||g' \
    "$FTTR_MK"
else
  echo "::warning::openwrt-fttr Makefile not found; skip recursion fixup"
fi
echo "STEP: feeds install -a"
./scripts/feeds install -a

if [ -d "${DAE_FEED}/honk" ]; then
  echo "STEP: verify daeuniverse packages are linked into buildroot"
  for pkg in honk luci-app-honk luci-lib-daeuniverse vmlinux-btf; do
    ./scripts/feeds install -p daeuniverse "$pkg"
    [ -s "package/feeds/daeuniverse/$pkg/Makefile" ] || {
      echo "::error::daeuniverse package $pkg was not linked into package/feeds/daeuniverse"
      exit 1
    }
    echo "  OK   daeuniverse package linked: $pkg"
  done
fi

echo "STEP: fix feed file permissions"
chmod -R go-w feeds/luci feeds/packages 2>/dev/null || true
find feeds/luci -path '*/root/usr/share/rpcd/ucode/*' -type f -exec chmod 0755 {} + 2>/dev/null || true
find feeds/luci -path '*/root/usr/share/rpcd/acl.d/*.json' -type f -exec chmod 0644 {} + 2>/dev/null || true
find feeds -path '*/root/usr/libexec/rpcd/*' -type f -print 2>/dev/null | while IFS= read -r f; do
  [ "$(head -c 2 "$f" 2>/dev/null)" = '#!' ] || continue
  tr -d '\r' < "$f" > "$f.lf" && cat "$f.lf" > "$f" && rm -f "$f.lf"
  chmod 0755 "$f"
done || true
echo "  OK   feeds 安装完成 + rpcd exec 插件 CRLF 归一化（两机型共用）"
