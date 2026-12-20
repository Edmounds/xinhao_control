#!/usr/bin/env bash
# A flash resets the MCU and runs the application. Do not probe automatically.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# != 2 || $1 != --h2 || ( $2 != cli && $2 != openocd ) ]]; then
    echo "烧录后会复位并初始化 DAC。先核对 H2 接线并隔离负载。" >&2
    echo "用法: $0 --h2 cli|openocd" >&2
    exit 2
fi
./scripts/build.sh
source scripts/env.sh
target=stm32h7_self_controller
cd "src/$target/build"
case "$2" in
    cli)
        exec STM32_Programmer_CLI -c port=SWD mode=UR -w "$target.bin" 0x08000000 -v -rst
        ;;
    openocd)
        exec openocd -f interface/stlink.cfg -f target/stm32h7x.cfg \
            -c "reset_config none; adapter speed 400; init; halt; flash write_image erase $target.elf; verify_image $target.elf; reset run; exit"
        ;;
esac
