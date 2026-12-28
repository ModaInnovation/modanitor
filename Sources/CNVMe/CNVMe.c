#include "CNVMe.h"
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <string.h>

// SDK 的 SMART 接口使用 COM 函数表，只读取健康日志。
IOReturn ReadNVMeHealth(io_service_t device, NVMeHealth *health) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score;
    IOReturn status = IOCreatePlugInInterfaceForService(device, kIONVMeSMARTUserClientTypeID,
                                                       kIOCFPlugInInterfaceID, &plugin, &score);
    if (status != kIOReturnSuccess) return status;
    if (!plugin) return kIOReturnError;

    IONVMeSMARTInterface **smart = NULL;
    HRESULT result = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
                                                (LPVOID *)&smart);
    if (result == S_OK && smart) {
        NVMeSMARTData data = {0};
        status = (*smart)->SMARTReadData(smart, &data);
        static const NVMeSMARTData empty = {0};
        if (status == kIOReturnSuccess && memcmp(&data, &empty, sizeof(data)) == 0) {
            // 空日志无法证明设备健康。
            status = kIOReturnError;
        }
        if (status == kIOReturnSuccess) {
            *health = (NVMeHealth){ data.CRITICAL_WARNING, data.PERCENTAGE_USED,
                                    data.DATA_UNITS_WRITTEN[0], data.DATA_UNITS_WRITTEN[1] };
        }
        (*smart)->Release(smart);
    } else {
        status = kIOReturnError;
        if (result == E_ACCESSDENIED) status = kIOReturnNotPermitted;
        if (result == E_NOINTERFACE) status = kIOReturnUnsupported;
    }
    IODestroyPlugInInterface(plugin);
    return status;
}
