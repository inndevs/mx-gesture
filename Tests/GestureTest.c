#include <assert.h>
#include "Gesture.h"

int main(void) {
    Gesture mouse = {0};
    assert(gestureMotion(&mouse, 0, -100) == NoAction);
    assert(gestureButton(&mouse, true) == NoAction);
    assert(gestureButton(&mouse, false) == MissionControl);
    assert(gestureButton(&mouse, false) == NoAction);

    assert(gestureButton(&mouse, true) == NoAction);
    assert(gestureMotion(&mouse, -35, 7) == NoAction);
    assert(gestureButton(&mouse, true) == NoAction);
    assert(gestureMotion(&mouse, -25, 4) == ShortcutC);
    assert(gestureMotion(&mouse, 200, 0) == NoAction);
    assert(gestureButton(&mouse, false) == NoAction);

    assert(gestureButton(&mouse, true) == NoAction);
    assert(gestureMotion(&mouse, 71, -43) == ShortcutM);
    assert(gestureButton(&mouse, false) == NoAction);
    assert(gestureButton(&mouse, true) == NoAction);
    assert(gestureMotion(&mouse, -29, -75) == AppExpose);
    assert(gestureButton(&mouse, false) == NoAction);
    assert(gestureButton(&mouse, true) == NoAction);
    assert(gestureMotion(&mouse, 10, 70) == MissionControl);
    assert(gestureButton(&mouse, false) == NoAction);
}
