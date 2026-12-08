#import "metrics.h"
#import <Foundation/Foundation.h>

int m5_thermal_state(void) {
    return (int)NSProcessInfo.processInfo.thermalState;
}

int m5_low_power_mode(void) {
    return NSProcessInfo.processInfo.isLowPowerModeEnabled;
}
