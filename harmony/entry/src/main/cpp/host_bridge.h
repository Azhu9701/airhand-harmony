#ifndef AIRHAND_HARMONY_HOST_BRIDGE_H
#define AIRHAND_HARMONY_HOST_BRIDGE_H

#include <napi/native_api.h>

napi_status RegisterHostBridge(napi_env env, napi_value exports);

#endif
