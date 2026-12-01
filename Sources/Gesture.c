#include "Gesture.h"
#include <stdlib.h>

enum { swipeDistance = 50, rearmPauseMs = 100, maximumTravel = 32767 };

static int addTravel(int total, int16_t delta) {
    int travel = total + delta;
    if (travel > maximumTravel) return maximumTravel;
    if (travel < -maximumTravel) return -maximumTravel;
    return travel;
}

Action gestureButton(Gesture *gesture, bool pressed, bool discardFirstMotion) {
    if (pressed == gesture->pressed) return NoAction;

    bool tapped = !pressed && !gesture->fired;
    *gesture = (Gesture){.pressed = pressed, .skipNextMotion = pressed && discardFirstMotion};
    return tapped ? MissionControl : NoAction;
}

Action gestureMotion(Gesture *gesture, int16_t dx, int16_t dy, uint64_t nowMs) {
    if (!gesture->pressed) return NoAction;
    if (gesture->skipNextMotion) {
        gesture->skipNextMotion = false;
        return NoAction;
    }
    if (dx == 0 && dy == 0) return NoAction;

    if (gesture->lastMotionMs && nowMs - gesture->lastMotionMs >= rearmPauseMs) {
        gesture->lastDirection = NoDirection;
        gesture->x = gesture->y = 0;
    }
    gesture->lastMotionMs = nowMs;

    const bool lastHorizontal = gesture->lastDirection == Left || gesture->lastDirection == Right;
    const bool lastVertical = gesture->lastDirection == Up || gesture->lastDirection == Down;
    int along = lastHorizontal ? dx : dy;
    int across = lastHorizontal ? dy : dx;
    if (gesture->lastDirection == Left || gesture->lastDirection == Up) along = -along;

    // Ignore cross-axis drift from the tail of the previous swipe. A reversal
    // or a turn starts a new stroke without waiting for the button to release.
    if ((lastHorizontal || lastVertical) && along > abs(across)) across = 0;
    gesture->x = addTravel(gesture->x, lastVertical ? (int16_t)across : dx);
    gesture->y = addTravel(gesture->y, lastHorizontal ? (int16_t)across : dy);
    if ((gesture->lastDirection == Left && gesture->x < 0) ||
        (gesture->lastDirection == Right && gesture->x > 0)) gesture->x = 0;
    if ((gesture->lastDirection == Up && gesture->y < 0) ||
        (gesture->lastDirection == Down && gesture->y > 0)) gesture->y = 0;

    int x = abs(gesture->x), y = abs(gesture->y);
    int dominant = x > y ? x : y;
    int cross = x > y ? y : x;
    // Give small swipes some fixed tolerance and require a clear leading axis.
    if (dominant < swipeDistance || (cross > 22 && cross * 5 > dominant * 3)) return NoAction;

    SwipeDirection direction = x > y ? (gesture->x < 0 ? Left : Right) : (gesture->y < 0 ? Up : Down);
    gesture->lastDirection = direction;
    gesture->fired = true;
    gesture->x = gesture->y = 0;
    switch (direction) {
        case Left: return ShortcutC;
        case Right: return ShortcutM;
        case Up: return AppExpose;
        case Down: return MissionControl;
        case NoDirection: return NoAction;
    }
}
