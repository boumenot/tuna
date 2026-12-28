#include "TunaContractVersion.h"

#ifndef TUNA_SWIFT_SERVICE_VERSION
#define TUNA_SWIFT_SERVICE_VERSION "0.0.0-dev+unknown"
#endif

const char *tuna_contract_service_version(void) {
    return TUNA_SWIFT_SERVICE_VERSION;
}
