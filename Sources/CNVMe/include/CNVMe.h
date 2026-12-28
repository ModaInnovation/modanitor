#pragma once

#include <IOKit/IOKitLib.h>

typedef struct {
    uint8_t warning;
    uint8_t used;
    uint64_t unitsLow;
    uint64_t unitsHigh;
} NVMeHealth;

IOReturn ReadNVMeHealth(io_service_t device, NVMeHealth *health);
