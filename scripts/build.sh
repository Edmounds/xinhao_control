#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
args=()
case "${1:-}" in
    '') ;;
    --clean) args+=(--clean-first) ;;
    *) echo "用法: $0 [--clean]" >&2; exit 2 ;;
esac
for tool in cmake ninja arm-none-eabi-gcc arm-none-eabi-objcopy arm-none-eabi-size; do
    command -v "$tool" >/dev/null || { echo "缺少 $tool，请检查 PATH 和 CLT_ROOT" >&2; exit 1; }
done
target=stm32h7_self_controller
cd "src/$target"
cmake -S . -B build -G Ninja
cmake --build build ${args[@]+"${args[@]}"}
for ext in elf hex bin; do
    test -s "build/$target.$ext"
    echo "$PWD/build/$target.$ext"
done
