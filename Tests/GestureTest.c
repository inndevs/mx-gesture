#include <assert.h>
#include "Gesture.h"

static void testTapsAndStaleMotion(void) {
    Gesture mouse = {0};
    assert(gestureMotion(&mouse, 0, -100, 1) == NoAction);
    assert(gestureButton(&mouse, true, true) == NoAction);
    assert(gestureMotion(&mouse, 200, 0, 2) == NoAction);
    assert(gestureMotion(&mouse, 3, 4, 3) == NoAction);
    assert(gestureButton(&mouse, false, true) == MissionControl);
    assert(gestureButton(&mouse, false, true) == NoAction);

    assert(gestureButton(&mouse, true, true) == NoAction);
    assert(gestureMotion(&mouse, 200, 0, 4) == NoAction);
    assert(gestureButton(&mouse, true, true) == NoAction);
    assert(gestureMotion(&mouse, -51, 4, 5) == ShortcutC);
    assert(gestureButton(&mouse, false, true) == NoAction);
}

static void testDirectionAndSuccessivePresses(void) {
    Gesture mouse = {0};
    assert(gestureButton(&mouse, true, false) == NoAction);
    assert(gestureMotion(&mouse, 50, -43, 1) == NoAction);
    assert(gestureMotion(&mouse, 24, 1, 2) == ShortcutM);
    assert(gestureButton(&mouse, false, false) == NoAction);
    assert(gestureButton(&mouse, true, false) == NoAction);
    assert(gestureMotion(&mouse, -29, -75, 3) == AppExpose);
    assert(gestureButton(&mouse, false, false) == NoAction);
    assert(gestureButton(&mouse, true, false) == NoAction);
    assert(gestureMotion(&mouse, 10, 70, 4) == MissionControl);
    assert(gestureButton(&mouse, false, false) == NoAction);
}

static void testChainedStrokes(void) {
    Gesture mouse = {0};
    assert(gestureButton(&mouse, true, false) == NoAction);
    assert(gestureMotion(&mouse, -55, 0, 1) == ShortcutC);
    assert(gestureMotion(&mouse, -500, -100, 2) == NoAction);
    assert(gestureMotion(&mouse, -90, -70, 3) == NoAction);
    assert(gestureMotion(&mouse, 29, 0, 4) == NoAction);
    assert(gestureMotion(&mouse, 25, 0, 5) == ShortcutM);
    assert(gestureMotion(&mouse, 4, -60, 6) == AppExpose);
    assert(gestureMotion(&mouse, 0, 0, 90) == NoAction);
    assert(gestureMotion(&mouse, 4, -53, 106) == AppExpose);
    assert(gestureButton(&mouse, false, false) == NoAction);
}

int main(void) {
    testTapsAndStaleMotion();
    testDirectionAndSuccessivePresses();
    testChainedStrokes();
}
