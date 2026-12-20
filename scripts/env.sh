#!/usr/bin/env bash
# Use an explicit CubeCLT installation if supplied. Otherwise prefer tools on PATH.
if [[ -n "${CLT_ROOT:-}" ]]; then
    if [[ ! -d "$CLT_ROOT/GNU-tools-for-STM32/bin" ]]; then
        echo "检查 CLT_ROOT 设置，找不到 STM32 工具链 ($CLT_ROOT)" >&2
        return 1
    fi
    export PATH="$CLT_ROOT/GNU-tools-for-STM32/bin:$CLT_ROOT/Ninja/bin:$CLT_ROOT/STM32CubeProgrammer/bin:$PATH"
else
    for dir in /opt/ST/STM32CubeCLT_*; do
        if [[ -d "$dir/GNU-tools-for-STM32/bin" ]]; then
            export PATH="$PATH:$dir/GNU-tools-for-STM32/bin:$dir/Ninja/bin:$dir/STM32CubeProgrammer/bin"
        fi
    done
    unset dir
fi
