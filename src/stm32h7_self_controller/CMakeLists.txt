cmake_minimum_required(VERSION 3.20)

# Set toolchain file if not passed via CLI
if(NOT CMAKE_TOOLCHAIN_FILE)
    set(CMAKE_TOOLCHAIN_FILE "${CMAKE_CURRENT_SOURCE_DIR}/cmake/gcc-arm-none-eabi.cmake")
endif()

project(stm32h7_self_controller C ASM)

set(H7_ROOT "${CMAKE_CURRENT_SOURCE_DIR}")
set(BOARD_ADC_SOURCES Core/Src/drv_ads8685.c Core/Src/drv_adc.c)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

# Architecture and MCU flags
set(CPU_PARAMETERS
    -mcpu=cortex-m7
    -mthumb
    -mfpu=fpv5-d16
    -mfloat-abi=hard
)

# Common compiler flags
add_compile_options(
    ${CPU_PARAMETERS}
    -Wall
    -fdata-sections
    -ffunction-sections
    -O2
    -g3
)

# Assembler flags
add_compile_options("$<$<COMPILE_LANGUAGE:ASM>:-x$<SEMICOLON>assembler-with-cpp>")

# Target executable
add_executable(${PROJECT_NAME}.elf)

# Preprocessor definitions
target_compile_definitions(${PROJECT_NAME}.elf PRIVATE
    USE_HAL_DRIVER
    STM32H723xx
)

# Include directories
target_include_directories(${PROJECT_NAME}.elf PRIVATE
    ${H7_ROOT}/Core/Inc
    ${H7_ROOT}/Core/Src
    ${H7_ROOT}/USB_DEVICE/App
    ${H7_ROOT}/USB_DEVICE/Target
    ${H7_ROOT}/Middlewares/ST/STM32_USB_Device_Library/Core/Inc
    ${H7_ROOT}/Middlewares/ST/STM32_USB_Device_Library/Class/CDC/Inc
    ${H7_ROOT}/Drivers/STM32H7xx_HAL_Driver/Inc
    ${H7_ROOT}/Drivers/STM32H7xx_HAL_Driver/Inc/Legacy
    ${H7_ROOT}/Drivers/CMSIS/Device/ST/STM32H7xx/Include
    ${H7_ROOT}/Drivers/CMSIS/Include
)

set(HAL_DIR ${H7_ROOT}/Drivers/STM32H7xx_HAL_Driver/Src)
set(USB_DIR ${H7_ROOT}/Middlewares/ST/STM32_USB_Device_Library)
target_sources(${PROJECT_NAME}.elf PRIVATE
    ${H7_ROOT}/startup_stm32h723xx.s
    ${H7_ROOT}/Core/Src/main.c
    ${H7_ROOT}/Core/Src/stm32h7xx_it.c
    ${H7_ROOT}/Core/Src/system_stm32h7xx.c
    ${H7_ROOT}/Core/Src/dwt_delay.c
    ${BOARD_ADC_SOURCES}
    ${H7_ROOT}/Core/Src/drv_ad5761.c
    ${H7_ROOT}/Core/Src/crosstalk.c
    ${H7_ROOT}/Core/Src/pa4_saw.c
    ${H7_ROOT}/Core/Src/drv_stepper.c
    ${H7_ROOT}/Core/Src/proto_usb.c
    ${H7_ROOT}/Core/Src/stm_engine.c
    ${H7_ROOT}/USB_DEVICE/App/usb_device.c
    ${H7_ROOT}/USB_DEVICE/App/usbd_cdc_if.c
    ${H7_ROOT}/USB_DEVICE/App/usbd_desc.c
    ${H7_ROOT}/USB_DEVICE/Target/usbd_conf.c
    ${USB_DIR}/Core/Src/usbd_core.c
    ${USB_DIR}/Core/Src/usbd_ctlreq.c
    ${USB_DIR}/Core/Src/usbd_ioreq.c
    ${USB_DIR}/Class/CDC/Src/usbd_cdc.c
    ${HAL_DIR}/stm32h7xx_hal.c
    ${HAL_DIR}/stm32h7xx_hal_cortex.c
    ${HAL_DIR}/stm32h7xx_hal_gpio.c
    ${HAL_DIR}/stm32h7xx_hal_pcd.c
    ${HAL_DIR}/stm32h7xx_hal_pcd_ex.c
    ${HAL_DIR}/stm32h7xx_hal_pwr.c
    ${HAL_DIR}/stm32h7xx_hal_pwr_ex.c
    ${HAL_DIR}/stm32h7xx_hal_rcc.c
    ${HAL_DIR}/stm32h7xx_hal_rcc_ex.c
    ${HAL_DIR}/stm32h7xx_ll_usb.c
)
target_compile_features(${PROJECT_NAME}.elf PRIVATE c_std_11)
target_link_libraries(${PROJECT_NAME}.elf PRIVATE m)

# Linker settings
set(LINKER_SCRIPT "${H7_ROOT}/STM32H723ZGTX_FLASH.ld")

target_link_options(${PROJECT_NAME}.elf PRIVATE
    ${CPU_PARAMETERS}
    -T${LINKER_SCRIPT}
    --specs=nano.specs
    --specs=nosys.specs
    -nostartfiles
    -Wl,-Map=${PROJECT_NAME}.map,--cref
    -Wl,--gc-sections,--print-memory-usage
)

# Post-build: generate hex, bin, and display size
add_custom_command(TARGET ${PROJECT_NAME}.elf POST_BUILD
    COMMAND ${CMAKE_OBJCOPY} -O ihex $<TARGET_FILE:${PROJECT_NAME}.elf> ${PROJECT_NAME}.hex
    COMMAND ${CMAKE_OBJCOPY} -O binary -S $<TARGET_FILE:${PROJECT_NAME}.elf> ${PROJECT_NAME}.bin
    COMMAND ${CMAKE_SIZE} $<TARGET_FILE:${PROJECT_NAME}.elf>
    COMMENT "Building ${PROJECT_NAME}.hex and ${PROJECT_NAME}.bin, and calculating size"
)
