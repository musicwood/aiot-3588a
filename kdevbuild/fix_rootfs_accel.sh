#!/bin/bash
# 为各发行版 rootfs 补齐 RK3588 硬件加速用户态组件
#
# 用法（在 kdevbuild/*_image.sh 里，mount rootfs.img /mnt 之后调用）：
#     bash "$(cd "$(dirname "$0")" && pwd)/fix_rootfs_accel.sh" /mnt || true
#
# 安装内容（仅 glibc aarch64 rootfs，musl/OpenWrt 自动跳过）：
#   GPU      : libmali Valhall G610 g24p0 x11-gbm（EGL/GLES/OpenCL/Vulkan）
#   RGA      : librga2 + 开发头文件
#   VPU/MPP  : librockchip_mpp / librockchip_vpu / libmpp_ext.so / mpp 测试工具
#              （libmpp_ext.so 由 tsukumijima/mpp-rockchip 750e76e 同源编译，
#               官方 deb 漏打了这个解码器/解析器插件）
#   NPU      : librknnrt.so（沿用 kdevbuild/back/ 里的预置版本）
#
# 本地调试可设置 KDEV_ACCEL_CACHE=/path/to/debs 复用已下载的 deb。
set -u

MNT="${1:-/mnt}"
ROOT="${MNT%/}"
[ -d "$MNT" ] || { echo "[accel] 警告: 挂载点 $MNT 不存在，跳过"; exit 0; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BACK_DIR="$SCRIPT_DIR/back"
CACHE_DIR="${KDEV_ACCEL_CACHE:-}"

# 只处理 glibc aarch64；OpenWrt/iStoreOS 等 musl 系统直接跳过
if [ ! -e "$ROOT/lib/ld-linux-aarch64.so.1" ] && \
   [ ! -e "$ROOT/usr/lib/ld-linux-aarch64.so.1" ] && \
   [ ! -e "$ROOT/lib64/ld-linux-aarch64.so.1" ] && \
   [ ! -e "$ROOT/usr/lib64/ld-linux-aarch64.so.1" ]; then
    echo "[accel] 未检测到 aarch64 glibc loader（musl/精简系统），跳过硬件加速库"
    exit 0
fi

if [ -d "$ROOT/usr/lib/aarch64-linux-gnu" ]; then
    LIB_REL="usr/lib/aarch64-linux-gnu"
elif [ -d "$ROOT/usr/lib64" ]; then
    LIB_REL="usr/lib64"
else
    LIB_REL="usr/lib"
    mkdir -p "$ROOT/usr/lib" 2>/dev/null || true
fi
LIB="$ROOT/$LIB_REL"
mkdir -p "$LIB" 2>/dev/null || true

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILED=0

fetch() {
    # fetch <url> <dest>
    url="$1"; dest="$2"; base="${url##*/}"; ok=0
    if [ -n "$CACHE_DIR" ] && [ -f "$CACHE_DIR/$base" ]; then
        cp -f "$CACHE_DIR/$base" "$dest" && return 0
    fi
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$dest" "$url" && ok=1
    fi
    if [ "$ok" -ne 1 ] && command -v wget >/dev/null 2>&1; then
        wget -q --tries=3 --timeout=30 -O "$dest" "$url" && ok=1
    fi
    if [ "$ok" -ne 1 ]; then
        rm -f "$dest"
        echo "[accel] 下载失败: $url"
    fi
    [ "$ok" -eq 1 ]
}

extract_deb() {
    # extract_deb <deb> <outdir>
    deb="$1"; out="$2"
    mkdir -p "$out"
    if command -v dpkg-deb >/dev/null 2>&1; then
        dpkg-deb -x "$deb" "$out"
        return $?
    fi
    data="$(ar t "$deb" 2>/dev/null | grep '^data\.tar' | head -1)"
    [ -n "$data" ] || return 1
    (cd "$out" && ar x "$deb" "$data" && tar -xf "$data" && rm -f "$data")
}

copy_pc() {
    # copy_pc <pkgconfig dir>
    src="$1"
    [ -d "$src" ] || return 0
    dest="$ROOT/usr/$LIB_REL/pkgconfig"
    mkdir -p "$dest"
    for f in "$src"/*.pc; do
        [ -f "$f" ] || continue
        base="${f##*/}"
        sed -E "s#^libdir=.*#libdir=/usr/$LIB_REL#" "$f" > "$dest/$base"
        chmod 644 "$dest/$base"
    done
}

copy_tree() {
    # copy_tree <src dir> <dest dir>
    src="$1"; dest="$2"
    [ -d "$src" ] || return 0
    mkdir -p "$dest"
    cp -a "$src"/. "$dest"/
}

# ---------------------------------------------------------------------------
# GPU: libmali Valhall G610 g24p0 x11-gbm
# ---------------------------------------------------------------------------
MALI_URL="https://github.com/tsukumijima/libmali-rockchip/releases/download/v1.9-1-20260923-ec78b74/libmali-valhall-g610-g24p0-x11-gbm_1.9-1_arm64.deb"
if fetch "$MALI_URL" "$TMP/libmali.deb" && extract_deb "$TMP/libmali.deb" "$TMP/mali"; then
    MSRC="$TMP/mali/usr/lib/aarch64-linux-gnu"
    if [ -d "$MSRC" ]; then
        # libmali 主体与 hook 放默认库目录
        cp -a "$MSRC"/libmali.so* "$LIB"/ 2>/dev/null || true
        cp -a "$MSRC"/libmali-hook.so* "$LIB"/ 2>/dev/null || true
        [ -f "$MSRC/libmali-hook-injector.a" ] && cp -a "$MSRC/libmali-hook-injector.a" "$LIB"/

        # 保留 mali 子目录，同时把 EGL/GLES/GBM/OpenCL/Vulkan 入口放到默认库目录，
        # 这样首次启动无需依赖 ldconfig cache 也能直接加载 Mali 用户态驱动
        mkdir -p "$LIB/mali"
        copy_tree "$MSRC/mali" "$LIB/mali"
        for spec in \
            "libEGL.so.1:libEGL.so" \
            "libGLESv1_CM.so.1:libGLESv1_CM.so" \
            "libGLESv2.so.2:libGLESv2.so" \
            "libMaliOpenCL.so.1:libMaliOpenCL.so" \
            "libMaliVulkan.so.1:libMaliVulkan.so" \
            "libgbm.so.1:libgbm.so"; do
            src="${spec%%:*}"; link="${spec##*:}"
            [ -f "$MSRC/mali/$src" ] || continue
            rm -f "$LIB/$src"
            cp -a "$MSRC/mali/$src" "$LIB/$src"
            ln -sf "$src" "$LIB/$link"
        done

        mkdir -p "$ROOT/lib/firmware"
        [ -f "$TMP/mali/lib/firmware/mali_csffw.bin" ] && \
            cp -f "$TMP/mali/lib/firmware/mali_csffw.bin" "$ROOT/lib/firmware/mali_csffw.bin"

        mkdir -p "$ROOT/etc/OpenCL/vendors" "$ROOT/usr/share/vulkan/icd.d" \
                 "$ROOT/etc/ld.so.conf.d" "$ROOT/etc/profile.d"
        [ -f "$TMP/mali/etc/OpenCL/vendors/mali.icd" ] && \
            cp -f "$TMP/mali/etc/OpenCL/vendors/mali.icd" "$ROOT/etc/OpenCL/vendors/mali.icd"
        [ -f "$TMP/mali/usr/share/vulkan/icd.d/mali.json" ] && \
            cp -f "$TMP/mali/usr/share/vulkan/icd.d/mali.json" "$ROOT/usr/share/vulkan/icd.d/mali.json"
        [ -f "$TMP/mali/etc/profile.d/mali-priority.sh" ] && \
            cp -f "$TMP/mali/etc/profile.d/mali-priority.sh" "$ROOT/etc/profile.d/mali-priority.sh"
        echo "/$LIB_REL/mali" > "$ROOT/etc/ld.so.conf.d/00-aarch64-mali.conf"
        chmod 644 "$ROOT/etc/ld.so.conf.d/00-aarch64-mali.conf"

        # libmali 的 X11 依赖 libxcb-dri2；精简系统升级 KDE 后可能仍然缺失
        if [ ! -e "$LIB/libxcb-dri2.so.0" ] && [ -f "$BACK_DIR/libxcb-dri2.so.0" ]; then
            cp -f "$BACK_DIR/libxcb-dri2.so.0" "$LIB/libxcb-dri2.so.0"
            chmod 644 "$LIB/libxcb-dri2.so.0"
            echo "[accel] 已补入 libxcb-dri2.so.0"
        fi

        mkdir -p "$ROOT/usr/$LIB_REL/pkgconfig"
        if [ -f "$TMP/mali/usr/lib/aarch64-linux-gnu/pkgconfig/mali.pc" ]; then
            sed -E "s#^libdir=.*#libdir=/usr/$LIB_REL#" \
                "$TMP/mali/usr/lib/aarch64-linux-gnu/pkgconfig/mali.pc" \
                > "$ROOT/usr/$LIB_REL/pkgconfig/mali.pc"
            chmod 644 "$ROOT/usr/$LIB_REL/pkgconfig/mali.pc"
        fi
        echo "[accel] 已安装 libmali g610 g24p0 x11-gbm"
    else
        echo "[accel] libmali 包内容异常，跳过 GPU 库"
        FAILED=1
    fi
else
    FAILED=1
fi

# ---------------------------------------------------------------------------
# RGA: librga2 + 开发头文件
# ---------------------------------------------------------------------------
RGA_BASE="https://github.com/tsukumijima/librga-rockchip/releases/download/v2.2.0-1-20261222-d75111e"
if fetch "$RGA_BASE/librga2_2.2.0-1_arm64.deb" "$TMP/librga2.deb" && \
   extract_deb "$TMP/librga2.deb" "$TMP/rga"; then
    if [ -d "$TMP/rga/usr/lib/aarch64-linux-gnu" ]; then
        cp -a "$TMP/rga/usr/lib/aarch64-linux-gnu"/librga.so* "$LIB"/
        echo "[accel] 已安装 librga"
    else
        FAILED=1
    fi
else
    FAILED=1
fi
if fetch "$RGA_BASE/librga-dev_2.2.0-1_arm64.deb" "$TMP/librga-dev.deb" && \
   extract_deb "$TMP/librga-dev.deb" "$TMP/rga-dev"; then
    copy_tree "$TMP/rga-dev/usr/include/rga" "$ROOT/usr/include/rga"
    copy_pc "$TMP/rga-dev/usr/lib/aarch64-linux-gnu/pkgconfig"
fi

# ---------------------------------------------------------------------------
# VPU/MPP: core + vpu + demos + libmpp_ext.so + 开发头文件
# ---------------------------------------------------------------------------
MPP_BASE="https://github.com/tsukumijima/mpp-rockchip/releases/download/v1.5.0-1-20260121-750e76e"
if fetch "$MPP_BASE/librockchip-mpp1_1.5.0-1_arm64.deb" "$TMP/mpp-core.deb" && \
   extract_deb "$TMP/mpp-core.deb" "$TMP/mpp-core"; then
    if [ -d "$TMP/mpp-core/usr/lib/aarch64-linux-gnu" ]; then
        cp -a "$TMP/mpp-core/usr/lib/aarch64-linux-gnu"/librockchip_mpp.so* "$LIB"/
        if [ -f "$BACK_DIR/libmpp_ext.so" ]; then
            install -m 755 "$BACK_DIR/libmpp_ext.so" "$LIB/libmpp_ext.so"
            echo "[accel] 已安装 libmpp_ext.so (MPP 解码器/解析器插件)"
        else
            echo "[accel] 警告: 缺少 $BACK_DIR/libmpp_ext.so，MPP 解码不可用"
            FAILED=1
        fi
        echo "[accel] 已安装 librockchip_mpp"
    else
        FAILED=1
    fi
else
    FAILED=1
fi
if fetch "$MPP_BASE/librockchip-vpu0_1.5.0-1_arm64.deb" "$TMP/mpp-vpu0.deb" && \
   extract_deb "$TMP/mpp-vpu0.deb" "$TMP/mpp-vpu0"; then
    [ -d "$TMP/mpp-vpu0/usr/lib/aarch64-linux-gnu" ] && \
        cp -a "$TMP/mpp-vpu0/usr/lib/aarch64-linux-gnu"/librockchip_vpu.so* "$LIB"/
fi
if fetch "$MPP_BASE/rockchip-mpp-demos_1.5.0-1_arm64.deb" "$TMP/mpp-demos.deb" && \
   extract_deb "$TMP/mpp-demos.deb" "$TMP/mpp-demos"; then
    if [ -d "$TMP/mpp-demos/usr/bin" ]; then
        mkdir -p "$ROOT/usr/bin"
        cp -a "$TMP/mpp-demos/usr/bin"/. "$ROOT/usr/bin"/
        chmod 755 "$ROOT/usr/bin"/mpi_* "$ROOT/usr/bin"/mpp_* "$ROOT/usr/bin"/vpu_api_test 2>/dev/null || true
        echo "[accel] 已安装 mpp 测试工具 (mpi_dec_test / mpi_enc_test / mpp_info_test 等)"
    fi
fi
if fetch "$MPP_BASE/librockchip-mpp-dev_1.5.0-1_arm64.deb" "$TMP/mpp-dev.deb" && \
   extract_deb "$TMP/mpp-dev.deb" "$TMP/mpp-dev"; then
    copy_tree "$TMP/mpp-dev/usr/include/rockchip" "$ROOT/usr/include/rockchip"
    copy_pc "$TMP/mpp-dev/usr/lib/aarch64-linux-gnu/pkgconfig"
fi

# ---------------------------------------------------------------------------
# NPU: librknnrt.so
# ---------------------------------------------------------------------------
if [ -f "$BACK_DIR/librknnrt.so" ]; then
    install -m 755 "$BACK_DIR/librknnrt.so" "$LIB/librknnrt.so"
    if [ "$LIB_REL" != "usr/lib" ] && [ ! -e "$ROOT/usr/lib/librknnrt.so" ]; then
        mkdir -p "$ROOT/usr/lib"
        case "$LIB_REL" in
            usr/lib/aarch64-linux-gnu) ln -sf "aarch64-linux-gnu/librknnrt.so" "$ROOT/usr/lib/librknnrt.so" ;;
            usr/lib64) ln -sf "../lib64/librknnrt.so" "$ROOT/usr/lib/librknnrt.so" ;;
        esac
    fi
    echo "[accel] 已安装 librknnrt.so"
fi

if [ "$FAILED" -eq 0 ]; then
    echo "[accel] 硬件加速用户态组件安装完成（Mali / RGA / MPP / RKNN）"
else
    echo "[accel] 警告: 部分组件安装失败，请检查上方日志或网络"
fi
exit 0
