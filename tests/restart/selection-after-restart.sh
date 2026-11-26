#!/usr/bin/env bash
#
# A hot-reload must not leave selection listeners pointed at the destroyed state.
#
# selection.watcher embeds its two wl_listeners in the userdata and links
# them into the seat; selection.acquire embeds a destroy listener in the userdata
# and the seat keeps its data source alive. The reload dropped neither, so every
# later clipboard change dispatched into objects belonging to a state that was
# gone, and the acquire path also luaL_unref'd an old-state ref against the new
# state's tracking table.
#
# One clipboard change is one seat set_selection, which the live watcher counts
# in SEL_CHANGES (see configs/rc-selection.lua). A watcher the reload left on
# the seat would dispatch through freed userdata; if its stale ref survived,
# it would find the rebuilt watcher at the same slot of the new tracking table
# and deliver the change to it a second time, so the count after the reload
# must stay at one. Counting non-object warnings would prove nothing: a handler
# that cannot find its object skips the emit silently.

. "$(dirname "$0")/lib.sh"

# The dispatch is synchronous: the acquire calls wlr_seat_set_selection inside the
# Lua chunk, wlroots emits set_selection from there, and the watcher's handler
# runs before the chunk returns, so there is nothing to wait for between the
# acquire and the count.
PROBE='ACQ = selection.acquire{selection = "CLIPBOARD", mime_types = {"text/plain"}}; return tostring(SEL_WATCHER.active) .. "|" .. tostring(ACQ.active) .. "|" .. SEL_CHANGES'

sw_start hr-sel --config "$RESTART_DIR/configs/rc-selection.lua" || finish

check_eval hr-sel "one clipboard change reaches the live watcher in Lua" \
    "$PROBE" "true|true|1"

sw_reload hr-sel || finish

check_eval hr-sel "the rebuilt state's watcher alone sees its own acquire" \
    "$PROBE" "true|true|1"

sw_check_log_clean hr-sel "post-reload log"

finish
