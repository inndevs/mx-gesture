#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef enum { NoAction, MissionControl, AppExpose, ShortcutC, ShortcutM } Action;
typedef enum { NoDirection, Left, Right, Up, Down } SwipeDirection;

typedef struct {
    bool pressed;
    bool fired;
    bool skipNextMotion;
    SwipeDirection lastDirection;
    uint64_t lastMotionMs;
    int x, y;
} Gesture;

Action gestureButton(Gesture *gesture, bool pressed, bool discardFirstMotion);
Action gestureMotion(Gesture *gesture, int16_t dx, int16_t dy, uint64_t nowMs);
