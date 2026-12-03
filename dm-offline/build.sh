#!/bin/sh
set -eu
DM_PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$DM_PROJECT_DIR"
if [ "${1:-}" = clean ]; then
  if [ "$#" -ne 1 ]; then
    printf '%s\n' '用法：./build.sh clean（不能与构建选项组合）。' >&2
    exit 64
  fi
  rm -rf -- "$DM_PROJECT_DIR/build"
  printf '%s\n' '已清理 build/。'
  exit 0
fi
DM_REUSE_NATIVE=
DM_RESUME=
DM_SKIP_VERSION_CHECK=
DM_CHECK_VERSION=
DM_OHOS_SDK=${DM_OHOS_SDK:-}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --reuse-native) DM_REUSE_NATIVE=--reuse-native; shift ;;
    --resume) DM_RESUME=1; shift ;;
    --skip-version-check) DM_SKIP_VERSION_CHECK=1; shift ;;
    --check-version) DM_CHECK_VERSION=1; shift ;;
    --help|-h)
      printf '%s\n' 'Usage: ./build.sh [--resume] [--reuse-native] [--ohos-sdk <native-directory>] [--skip-version-check]' \
        '       ./build.sh --check-version' \
        '       ./build.sh clean' \
        'clean                 删除整个 build/，包括缓存、测试产物和续建记录；保留 dist/。' \
        '--check-version       只检查 Dart SDK 源码的官方最新稳定版，不构建。' \
        '--skip-version-check  跳过在线检查，完全离线构建。'
      exit 0 ;;
    --ohos-sdk)
      if [ "$#" -lt 2 ]; then printf '%s\n' '缺少 --ohos-sdk 的路径参数（OHOS Native SDK 目录）。' >&2; exit 64; fi
      DM_OHOS_SDK=$2; shift 2 ;;
    *) printf '%s\n' '未知选项；运行 ./build.sh --help 查看用法。' >&2; exit 64 ;;
  esac
done
export DM_OHOS_SDK
if [ -n "$DM_CHECK_VERSION" ] && [ -n "$DM_SKIP_VERSION_CHECK" ]; then
  printf '%s\n' '--check-version 与 --skip-version-check 不能同时使用。' >&2
  exit 64
fi
if [ -e build/stages ] && [ -z "$DM_RESUME" ] && [ -z "$DM_CHECK_VERSION" ]; then
  printf '%s\n' 'build/stages already exists; move/remove build or use --resume' >&2
  exit 64
fi
mkdir -p build/tmp build/cache/pub
export TMPDIR="$DM_PROJECT_DIR/build/tmp/"
export PUB_CACHE="${PUB_CACHE:-$DM_PROJECT_DIR/build/cache/pub}"
export PYTHONDONTWRITEBYTECODE=1
if ! command -v python3 >/dev/null 2>&1; then
  printf '%s\n' '缺少 Python 3（需要 >= 3.10）。请执行 brew install python，并确保 python3 位于 PATH 中。' >&2
  exit 1
fi
if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)'; then
  printf '%s\n' 'Python 3 无法运行或版本低于 3.10。请执行 brew install python（或 brew upgrade python），并检查 PATH。' >&2
  exit 1
fi
set --
if [ -n "$DM_RESUME" ]; then set -- "$@" --resume; fi
if [ -n "$DM_REUSE_NATIVE" ]; then set -- "$@" --reuse-native; fi
if [ -n "$DM_SKIP_VERSION_CHECK" ]; then set -- "$@" --skip-version-check; fi
if [ -n "$DM_CHECK_VERSION" ]; then set -- "$@" --check-version; fi
exec python3 -B dm/native/tool/offline_build.py "$@"
