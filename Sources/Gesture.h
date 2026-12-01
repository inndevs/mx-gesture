#pragma once
#include <stdbool.h>

typedef enum { NoAction, MissionControl, AppExpose, ShortcutC, ShortcutM } Action;

typedef struct {
    bool pressed;
    bool fired;
    int x, y;
} Gesture;

Action gestureButton(Gesture *gesture, bool pressed);
Action gestureMotion(Gesture *gesture, int dx, int dy);
