// OpenHarmony's hilog, for building napi_dealer.cpp as a node addon (../build.sh): nothing is logged.
#pragma once
#define LOG_APP 0
#define OH_LOG_INFO(type, ...) ((void)0)
#define OH_LOG_WARN(type, ...) ((void)0)
#define OH_LOG_ERROR(type, ...) ((void)0)
