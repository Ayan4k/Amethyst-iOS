#include "../Natives/GameRefreshRate.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    assert(AMGameRefreshRate(AMGameRefreshAuto, 120, false, 0) == 120);
    assert(AMGameRefreshRate(AMGameRefresh60, 120, false, 0) == 60);
    assert(AMGameRefreshRate(AMGameRefresh120, 60, false, 0) == 60);
    assert(AMGameRefreshRate(AMGameRefresh120, 90, false, 1) == 90);
    for (int thermal = -1; thermal <= 3; ++thermal) {
        for (int power = 0; power <= 1; ++power) {
            assert(AMGameRefreshRate(AMGameRefresh120, 120, power, thermal) == 120);
            assert(AMGameRefreshRate(AMGameRefresh120, 144, power, thermal) == 120);
            assert(AMGameRefreshRate(AMGameRefresh120, 60, power, thermal) == 60);
            assert(AMGameRefreshRate(AMGameRefresh120, 0, power, thermal) == 0);
        }
    }
    assert(AMGameRefreshRate(AMGameRefreshAuto, 120, true, 0) == 60);
    assert(AMGameRefreshRate(AMGameRefreshAuto, 120, false, 2) == 60);
    assert(AMGameRefreshRate(AMGameRefresh60, 120, false, 3) == 30);
    assert(AMGameRefreshRate(AMGameRefreshAuto, 120, true, 3) == 30);
    assert(AMGameRefreshRate(AMGameRefreshAuto, 120, false, -1) == 60);
    assert(AMGameRefreshRate(AMGameRefreshAuto, 0, false, 0) == 0);
    puts("refresh policy: display cap, nominal, low-power, thermal, and unavailable screen passed");
}
