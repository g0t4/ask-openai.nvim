---
description: See and control the macOS GUI (read any app's accessibility tree, type into the focused field, move/click the mouse) using pyobjc via uv. Use for "what's on screen", "type this into my chat box", UI automation, or a11y inspection.
---

# macOS Accessibility (AX) Automation

Give the agent eyes (`AXUIElement`) and hands (`CGEvent`) on the Mac. All via **pyobjc run through `uv`** — no persistent install needed, no venv juggling.

## Running pyobjc scripts

```bash
uv run --no-project \
  --with pyobjc-framework-Cocoa,pyobjc-framework-ApplicationServices,pyobjc-framework-Quartz \
  python /tmp/script.py
```

- `--no-project` avoids picking up the ambient venv/pyproject.
- Add frameworks as needed: `Cocoa` (AppKit/Foundation/NSWorkspace), `ApplicationServices` (AXUIElement), `Quartz` (CGEvent mouse/keyboard).
- Permission: the host process (Terminal/iTerm2 running the agent) must be trusted in System Settings → Privacy & Security → Accessibility. Otherwise AX calls return `kAXErrorAPIDisabled (-25211)`. Posting CGEvents usually works without it.

## Eyes: inspect the UI

```python
from AppKit import NSWorkspace
from ApplicationServices import (
    AXUIElementCreateApplication, AXUIElementCopyAttributeValue,
    AXUIElementCopyAttributeNames, kAXErrorSuccess,
    kAXFocusedUIElementAttribute, kAXChildrenAttribute,
    kAXRoleAttribute, kAXTitleAttribute, kAXValueAttribute,
)

def attr(el, name):
    err, val = AXUIElementCopyAttributeValue(el, name, None)  # out args are returned in a tuple
    return val if err == kAXErrorSuccess else None

frontmost = NSWorkspace.sharedWorkspace().frontmostApplication()
app_el = AXUIElementCreateApplication(frontmost.processIdentifier())

focused = attr(app_el, kAXFocusedUIElementAttribute)
print(attr(focused, kAXRoleAttribute), attr(focused, kAXValueAttribute))

# walk the tree: AXWindows -> AXChildren (recurse, cap depth/children to stay sane)
```

Notes:
- AX out/inout args come back in a tuple (pyobjc convention): `err, value = AXUIElementCopyAttributeValue(...)`.
- Error codes: `kAXErrorSuccess` (0), `kAXErrorAPIDisabled` (-25211), etc. Map them explicitly if it matters.
- iTerm2 gotcha: the focused element is one giant `AXTextArea` whose `AXValue` is the *entire terminal scrollback* — reading it back does NOT verify what landed in an inner app (e.g. a Neovim chat box). Terminal contents are not editable via AX; use keystrokes instead.

## Hands: type into the focused field

Synthetic keystrokes with a unicode string. **Critical gotcha (learned the hard way):**

> Put the unicode string on the **keydown** event ONLY. If you also set it on keyup,
> the input method emits the character TWICE ("hheelllloo"). Post to `kCGHIDEventTap`
> only — posting to both HID and session taps also doubles input.

```python
import time
from Quartz import (
    CGEventCreateKeyboardEvent, CGEventKeyboardSetUnicodeString, CGEventPost,
    kCGHIDEventTap,
)

def post_char(char):
    down = CGEventCreateKeyboardEvent(None, 0, True)
    up = CGEventCreateKeyboardEvent(None, 0, False)
    CGEventKeyboardSetUnicodeString(down, len(char), char)  # unicode on DOWN only
    CGEventPost(kCGHIDEventTap, down)
    time.sleep(0.02)
    CGEventPost(kCGHIDEventTap, up)                          # plain keyup

for ch in "hello":   # ~0.02-0.03s between chars is reliable
    post_char(ch)
```

Common keycodes (used with `CGEventCreateKeyboardEvent(None, keycode, bool)`, no unicode remap):

| keycode | key |
|---|---|
| 36 | Return |
| 48 | Tab |
| 51 | Delete/Backspace |
| 53 | Escape |
| 117 | Forward delete |

Arrow keys: 123/124/125/126. Home/End/PageUp/Down: 115/119/116/121.

## Hands: mouse

```python
from Quartz import (
    CGEventCreateMouseEvent, CGEventPost, CGWarpMouseCursorPosition,
    CGDisplayBounds, kCGEventMouseMoved, kCGEventLeftMouseDown,
    kCGEventLeftMouseUp, kCGHIDEventTap,
)

bounds = CGDisplayBounds(0)
cx, cy = bounds.origin.x + bounds.size.width / 2, bounds.origin.y + bounds.size.height / 2
CGWarpMouseCursorPosition((cx, cy))  # instant jump

move = CGEventCreateMouseEvent(None, kCGEventMouseMoved, (x, y), kCGEventMouseMoved)
CGEventPost(kCGHIDEventTap, move)

# click:
down = CGEventCreateMouseEvent(None, kCGEventLeftMouseDown, (x, y), 0)
up = CGEventCreateMouseEvent(None, kCGEventLeftMouseUp, (x, y), 0)
CGEventPost(kCGHIDEventTap, down); time.sleep(0.05); CGEventPost(kCGHIDEventTap, up)
```

`CGWarpMouseCursorPosition` bypasses event taps (no mouseMoved delivered); use posted `kCGEventMouseMoved` events when apps need to *see* the movement.

## Buttons via AX (no pixel clicking needed)

```python
from ApplicationServices import AXUIElementPerformAction, kAXPressAction
AXUIElementPerformAction(button_element, kAXPressAction)
```

Find buttons by walking `AXChildren` and matching `kAXRoleAttribute == "AXButton"` + description.

## Safety

- Typing goes wherever focus is — **verify the focused element first** (`kAXFocusedUIElementAttribute`, check role/description) before typing or pressing Return.
- Prefer short, benign test strings when developing; a stray Return can submit forms or trigger commands.
- To clear a field, send N backspaces (keycode 51), not select-all+delete, unless you've confirmed what's selected.
- The doubling bug is the canonical failure mode: if typed text arrives doubled, suspect unicode-on-keyup or double event taps before anything else.

## The Hammerspoon bridge (Wes's setup — prefer this!)

Wes runs Hammerspoon with `hs.ipc.cli = true`, so the agent can execute Lua **in the live
Hammerspoon process** — real `hs.axuielement` objects, his helper library loaded:

```bash
cat > /tmp/explore.lua << 'EOF'
-- walk + print any tree from the live process
EOF
hs -c 'dofile("/tmp/explore.lua")'
```

Why this beats raw pyobjc for Wes:
- His helpers in `dotfiles/.config/hammerspoon/config/ax/helpers.lua` (requires
  `require("config.ax.helpers")` first) give ergonomic navigation:
  `:window_by_title`, `:button_by_description_matching(pattern)`, `:menuItem_by_title`,
  `:checkbox_by_description`, `:firstChild(predicate)`, typed accessors (`axTitle()`,
  `axFrame()` — nil becomes `""`), and `wait_for_element_then_press_it` / `press_if_exists`
  for robust polling instead of brittle sleeps.
- **Macro authoring is built in**: `elem:findUniqueReference()` prints a copy-pasteable
  Lua ref (`menuItem('New Window')`, `window_by_title('...')`); `BuildHammerspoonLuaTo(elem)`
  prints the full call chain from the app element.
- Menus: `hs.application:findMenuItem(title)` returns `{enabled, ticked}` (NO title field —
  good for state checks, walk the tree for refs). `macros/frontmost.lua` has `PressMenuItem`
  (regex-capable) as the house way to trigger menu items. `hs.application:selectMenuItem`
  is the fastest path when it works.
- Menus are LAZY: `AXChildren` of a menu bar item is empty until pressed open
  (`item:performAction("AXPress")`, read children, then Escape to close).
- Window buttons (close/minimize/zoom) have empty descriptions — reference by
  `axSubrole()` (`AXCloseButton` etc.) or index; `findUniqueReference` returning nil
  means "not uniquely identifiable, don't write a brittle macro".
- LuaJIT quirks: no `300_000` number separators; keep explore scripts in files (shell
  quoting of Lua one-liners is misery).

Workflow for "make me a macro": explore tree via `hs -c` → pick element → print its
`findUniqueReference()` → write macro in `config/macros/<app>/` following existing
patterns → wire hotkey following `config/hotkeys.lua`.
