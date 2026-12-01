#include "Gesture.h"
#include <stdlib.h>

Action gestureButton(Gesture *gesture, bool pressed) {
    if (pressed == gesture->pressed) return NoAction;

    bool tapped = !pressed && !gesture->fired;
    *gesture = (Gesture){.pressed = pressed};
    return tapped ? MissionControl : NoAction;
}

Action gestureMotion(Gesture *gesture, int dx, int dy) {
    if (!gesture->pressed || gesture->fired) return NoAction;

    gesture->x += dx;
    gesture->y += dy;
    int x = abs(gesture->x), y = abs(gesture->y);
    const int threshold = 60;
    if (x < threshold && y < threshold) return NoAction;

    gesture->fired = true;
    if (x > y) return gesture->x < 0 ? ShortcutC : ShortcutM;
    return gesture->y < 0 ? AppExpose : MissionControl;
}
