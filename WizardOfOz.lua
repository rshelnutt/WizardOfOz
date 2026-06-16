--[[
Wizard of Oz v0.6.0

Copyright © 2026 Blace
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

* Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.
* Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.
* Neither the name of Wizard of Oz nor the names of its contributors may be
used to endorse or promote products derived from this software without
specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL BLACE BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
]]

--[[
    Wizard of Oz - Castle Oztroja Brass Statue passcode hacker

    Mechanism (validated piece by piece):
      target : inject incoming 0x058 (Lock Target) -> we own the statue as target
      talk   : 0x01A (Action) -> wait incoming 0x032 (menu "Say the vow / All
               right / Not right now")
      select : setkey Enter -> "All right" -> PASSWORD ENTRY SCREEN  (REQUIRED;
               never remove -- see memory: statue-enter-required)
      enter  : windower.copy_to_clipboard(word) -> 'paste' -> the word lands in
               the password box (native clipboard, no external program, no flash)
      submit : setkey Enter -> the CLIENT fires its OWN real 0x060 with the text
      result : incoming 0x05C            = correct, advance to next word
               incoming 0x036            = incorrect
               incoming 0x052 with NO 0x05C/0x036 = correct AND final (3rd word)
                                           -> the trap door opens

    Words: 3 of a 10 pool, order-independent, daily reset at Vana'diel midnight.
    A correct word keeps the same session open (the box reappears for the next
    word). A wrong word auto-closes the event, so we re-handshake and replay the
    words already found to get back to the open slot.
]]

_addon.name     = 'woz'
_addon.author   = 'Regatz (Blace)'
_addon.version  = '1.0.0'
_addon.commands = {'woz'}

require('strings')
require('coroutine')
local config  = require('config')
local texts   = require('texts')
local packets = require('packets')

local help_text = [[
-----------------------------------------------------------
Wizard of Oz v1.0.0 -- Author: Regatz@Odin (Blace@Ifrit) GH:rshelnutt
-----------------------------------------------------------
    Submit an issue on GitHub if you have any problems.
    This is an automated Castle Oztroja brass-statue passcode
    tool that uses packet injection and clipboard paste; use at
    your own risk (however minor it may be).

    //woz start    -- hack the statue you're standing at (or click the box)
    //woz stop     -- cancel a run in progress
    //woz reset    -- clear the found passwords
    //woz debug    -- toggle in-game echo (default off)
    //woz show | hide
]]

-------------------------------------------------------------------------------
-- Constants (static NPC)
-------------------------------------------------------------------------------
local STATUE_ID    = 0x010971E1
local STATUE_INDEX = 0x01E1
local DICT = {'Buxu', 'Deggi', 'Duzu', 'Gadu', 'Haqa', 'Mjuu', 'Mong', 'Ouzi', 'Puqu', 'Xicu'}

local BOX_OPEN      = 0.75    -- the ONE timer: "All right" -> first box (client-side, no packet)
local NEXT_PASTE    = 0.75    -- settle after the 0x05C verdict re-opens the box for the next word
local PASTE_ENTER   = 0.25    -- after paste, before Enter: let the text land
local DELAY_BETWEEN = 0.8     -- between sessions (after a wrong word closes the menu)
local TIMEOUT       = 3.0     -- wait for a verdict packet

local ARMED = true            -- false = no packets injected at all

-------------------------------------------------------------------------------
-- Runtime state
-------------------------------------------------------------------------------
local menu_open     = false
local session_fresh = false                        -- true right after "All right" opens the box
local client_status = 0                            -- 0 idle, 4 in event (status change)
local await         = { active = false }  -- per-submit flags: wrong / correct / done

-------------------------------------------------------------------------------
-- Packet helpers
-------------------------------------------------------------------------------
local function entity_id(data)
    return data:byte(5) + data:byte(6) * 0x100 + data:byte(7) * 0x10000 + data:byte(8) * 0x1000000
end

-- Read the printable ASCII run starting at byte `off` (used to read the word the
-- client actually submitted in its 0x060).
local function ascii_at(data, off)
    local s = {}
    for i = off, #data do
        local b = data:byte(i)
        if b < 0x20 or b >= 0x7F then break end
        s[#s + 1] = string.char(b)
    end
    return table.concat(s)
end

local function inject_target()
    if not ARMED then return false end
    local me = windower.ffxi.get_mob_by_target('me')
    if not me then return false end
    packets.inject(packets.new('incoming', 0x058, {
        ['Player'] = me.id, ['Target'] = STATUE_ID, ['Player Index'] = me.index }))
    return true
end

local function inject_talk()
    packets.inject(packets.new('outgoing', 0x01A, {
        ['Target'] = STATUE_ID, ['Target Index'] = STATUE_INDEX,
        ['Category'] = 0, ['Param'] = 0, ['_unknown1'] = 0 }))
end

-- Set the clipboard via Windower's native function -- in-process, no external
-- program, no console window. Returns false only if the call errors.
local function set_clipboard(text)
    return pcall(windower.copy_to_clipboard, text)
end

-------------------------------------------------------------------------------
-- Display: a single draggable box (one bg, one padding); clicks are hit-tested
-- by line -- line 7 = action/status, line 8 = Reset.
-------------------------------------------------------------------------------
local DASH, GREEN, RESET = '—', '\\cs(0,255,0)', '\\cr'
local defaults = {}
defaults.pos   = { x = 400, y = 300 }
defaults.text  = { font = 'Consolas', size = 12, red = 255, green = 255, blue = 255, alpha = 255 }
defaults.bg    = { red = 0, green = 0, blue = 0, alpha = 200, visible = true }
defaults.flags = { draggable = true, bold = true }
local settings = config.load(defaults)
settings.padding = 12                 -- force it: the texts lib otherwise defaults padding to 0
local box = texts.new('', settings)   -- one box: bg + draggable
local PAD = 12
local last_saved = { x = settings.pos.x, y = settings.pos.y }

local hack = { running = false, cancel = false, status = 'idle' }
local found, found_set = {}, {}
local debug = false      -- //woz debug toggles in-game echo; defaults off
local function out(c, m) if debug then windower.add_to_chat(c or 207, 'woz: ' .. m) end end

local MAX_YALMS = 5
local function in_range()
    local statue = windower.ffxi.get_mob_by_index(STATUE_INDEX)
    local me = windower.ffxi.get_mob_by_target('me')
    if not (statue and me and statue.x and me.x) then return false end
    local dx, dy = me.x - statue.x, me.y - statue.y
    return dx * dx + dy * dy <= MAX_YALMS * MAX_YALMS
end


-------------------------------------------------------------------------------
-- Render
-------------------------------------------------------------------------------
local RUN_FRAMES = { 'Running', 'Running.', 'Running. .', 'Running. . .' }
local run_fi = 1
local hit = {}        -- clickable action -> line index, rebuilt every render
local nlines = 0      -- current line count, for click hit-testing

local function word_line(i)
    local w = found[i]
    if w then return 'Word %d: %s%s%s':format(i, GREEN, w, RESET) end
    return 'Word %d: %s':format(i, DASH)
end
local function update_display()
    local lines = {
        'Wizard of Oz',
        '==================',
        word_line(1),
        word_line(2),
        word_line(3),
        ' ',                 -- blank line (where the bar used to be)
    }
    hit = {}
    -- line 7: primary action / status
    if hack.running then
        lines[#lines + 1] = RUN_FRAMES[run_fi]               -- status (not clickable)
    else
        lines[#lines + 1] = '[Click To Start]'; hit.start = #lines
    end
    -- line 8: controls on ONE line -- [Stop] (left, while running) and [Reset]
    -- (right, whenever any word is found), separated by a non-clickable gap.
    if hack.running or #found > 0 then
        local line8
        hit.stop_c, hit.reset_c = nil, nil
        if hack.running and #found > 0 then
            line8 = '[Stop]     [Reset]'           -- Stop cols 1-6, gap 7-11, Reset 12-18
            hit.stop_c, hit.reset_c = {1, 6}, {12, 99}
        elseif hack.running then
            line8 = '[Stop]'
            hit.stop_c = {1, 6}
        else                                       -- idle + found: Reset only, no leading gap
            line8 = '[Reset]'
            hit.reset_c = {1, 99}
        end
        lines[#lines + 1] = line8
        hit.ctrl = #lines
    end
    nlines = #lines
    box:text(table.concat(lines, '\n'))
    box:show()
end
local function add_found(w)
    if not found_set[w] then found_set[w] = true; found[#found + 1] = w end
end
local function do_reset()
    hack.cancel = true            -- stop any run in progress
    found, found_set = {}, {}
    hack.status = 'idle'
    update_display()
end
-- "Running" loader: cycles Running / Running. / Running. . / Running. . . @ 0.5s.
local function animate()
    run_fi = 1
    while hack.running do
        update_display()
        run_fi = run_fi % #RUN_FRAMES + 1
        coroutine.sleep(0.5)
    end
    update_display()    -- restore the [Click To Start] line
end

-------------------------------------------------------------------------------
-- State machine
-------------------------------------------------------------------------------
local function wait_flag(getter, timeout)
    local t = 0
    while not getter() and t < timeout and not hack.cancel do coroutine.sleep(0.1); t = t + 0.1 end
    return getter()
end

-- Cancellable sleep: bails the instant the run is cancelled (Escape / //woz stop).
local function nap(dur)
    local t = 0
    while t < dur and not hack.cancel do coroutine.sleep(0.1); t = t + 0.1 end
end

-- target, talk, wait for the 0x032 menu, then ENTER to select "All right".
-- *** THE ENTER IS REQUIRED *** -- it advances to the password entry screen.
-- NEVER remove it. (See memory: statue-enter-required.)
local function open_menu()
    if not inject_target() then return false end
    coroutine.sleep(0.2)
    menu_open = false
    inject_talk()
    if not wait_flag(function() return menu_open end, TIMEOUT) then return false end
    coroutine.sleep(0.3)
    windower.send_command('setkey enter down; wait 0.05; setkey enter up')   -- "All right" (REQUIRED)
    session_fresh = true     -- submit() waits for the box (BOX_OPEN, with retry) before pasting
    return true
end

-- Wait for the client to return to idle (status 0) before the next handshake;
-- a wrong word auto-closes the event (status 4 -> 0 is automatic).
local function close_and_wait()
    wait_flag(function() return client_status == 0 end, 3.0)
    coroutine.sleep(0.3)
end

-- Enter one password: wait the period, paste, Enter, then verify the client
-- actually submitted our word (its own 0x060). If it didn't (the box wasn't
-- open), wait and try again -- up to 3 attempts. After 3 misses, press Escape to
-- clear the box/event and return 'restart' so run() re-handshakes.
-- On a landed submit, classify the reply:
--   'wrong'   = a 0x036 arrived (INCORRECT). A wrong word late in the sequence
--               also sends a re-prompt 0x05C, so 0x036 MUST win over 0x05C.
--   'correct' = a 0x05C arrived and no 0x036.
--   'none'    = released with neither -> the 3rd correct word (door opens).
local function submit(word)
    for attempt = 1, 3 do
        if hack.cancel then return 'none' end
        await.active = true
        await.wrong, await.correct, await.done, await.sent = false, false, false, nil
        set_clipboard(word)
        nap(session_fresh and BOX_OPEN or NEXT_PASTE)
        session_fresh = false
        if hack.cancel then await.active = false; return 'none' end
        windower.send_command('paste')       -- word -> password box
        coroutine.sleep(PASTE_ENTER)         -- let the text land
        windower.send_command('setkey enter down; wait 0.05; setkey enter up')   -- client submits its 0x060
        -- proof the paste landed: the client sent a 0x060 carrying our word
        local t = 0
        while await.sent == nil and t < 1.5 and not hack.cancel do
            coroutine.sleep(0.1); t = t + 0.1
        end
        if await.sent == word then
            local t2 = 0
            while not await.done and t2 < TIMEOUT and not hack.cancel do
                coroutine.sleep(0.1); t2 = t2 + 0.1
            end
            await.active = false
            if await.wrong then return 'wrong'
            elseif await.correct then return 'correct'
            else return 'none' end
        end
        await.active = false      -- nothing submitted: box wasn't open -> retry
    end
    windower.send_command('setkey escape down; wait 0.1; setkey escape up')   -- clear stuck box
    return 'restart'
end

local function finish()
    hack.running = false
    update_display()
end

function run()
    -- found persists across runs; only //woz reset (or Reset) clears it.
    local wrong = {}

    -- A previous stop can leave the password box / event open. Close it and wait
    -- for idle so the first handshake doesn't talk into a still-open event.
    if client_status ~= 0 then
        windower.send_command('setkey escape down; wait 0.1; setkey escape up')
        wait_flag(function() return client_status == 0 end, 2.0)
        coroutine.sleep(0.3)
    end

    while not hack.cancel do
        if not open_menu() then
            hack.status = 'failed'
            out(123, 'could not open the statue (are you at it, in range?).')
            finish()
            return
        end

        -- Replay the known-correct words to reach the open slot. If all 3 are
        -- already known, replaying the 3rd re-opens the door.
        local proceed = true
        for i, w in ipairs(found) do
            if hack.cancel then break end
            local r = submit(w)
            if hack.cancel then break end          -- killed mid-submit: record nothing
            if r == 'correct' then
                -- advanced to the next slot
            elseif r == 'none' and i == #found and #found == 3 then
                hack.status = 'complete'
                out(158, 'COMPLETE -- door open: ' .. table.concat(found, ', '))
                finish()
                return
            elseif r == 'wrong' then
                -- This stored word is no longer correct (daily pool changed). Keep
                -- the words that still replayed correct (slots before it) and drop
                -- this one plus any after it -- so a wrong 1st word clears 2 & 3,
                -- a wrong 2nd word keeps the 1st, etc.
                local kept = {}
                for k = 1, i - 1 do kept[k] = found[k] end
                found, found_set, wrong = kept, {}, {}
                for _, fw in ipairs(found) do found_set[fw] = true end
                update_display()
                proceed = false
                break
            else
                proceed = false      -- 'restart' (paste failed 3x, escaped) -> keep found, re-enter
                break
            end
        end
        if hack.cancel then break end

        if proceed then
            for _, w in ipairs(DICT) do
                if hack.cancel then break end
                if not found_set[w] and not wrong[w] then
                    local r = submit(w)
                    if hack.cancel then break end   -- killed mid-submit: record nothing
                    if r == 'correct' then
                        add_found(w); update_display(); out(158, 'correct: ' .. w)
                        -- stay in this session; the box advances to the next slot
                    elseif r == 'wrong' then
                        wrong[w] = true
                        break                    -- the wrong word auto-closed the menu
                    elseif r == 'none' and #found == 2 then   -- 3rd word landed, no verdict = door
                        add_found(w); update_display()
                        hack.status = 'complete'
                        out(158, 'COMPLETE -- door open: ' .. table.concat(found, ', '))
                        finish()
                        return
                    else
                        break                    -- 'restart' (3 misses, escaped) or stray -> re-handshake
                    end
                end
            end
            local remaining = false
            for _, w in ipairs(DICT) do
                if not found_set[w] and not wrong[w] then remaining = true; break end
            end
            if not remaining and #found < 3 then
                hack.status = 'failed'
                out(123, 'exhausted the dictionary (' .. #found .. '/3 found).')
                finish()
                return
            end
        end

        close_and_wait()
        nap(DELAY_BETWEEN)
    end

    hack.status = 'idle'
    finish()
end

local function start_hack()
    if hack.running then return false end
    if not ARMED then out(123, 'injector disabled.'); return false end
    if not in_range() then
        hack.status = 'toofar'
        update_display()
        out(123, 'too far — move within 5 yalms of the statue.')
        return false
    end
    hack.cancel = false
    hack.running = true
    hack.status = 'running'
    update_display()
    coroutine.schedule(run, 0)
    coroutine.schedule(animate, 0)
    return true
end

-------------------------------------------------------------------------------
-- Hooks
-------------------------------------------------------------------------------
windower.register_event('incoming chunk', function(id, data)
    if id == 0x032 and entity_id(data) == STATUE_ID then
        menu_open = true
    end
    if await.active then
        if id == 0x05C then
            await.correct = true
        elseif id == 0x036 and entity_id(data) == STATUE_ID then
            await.wrong = true
        elseif id == 0x052 then
            await.done = true              -- the verdict packets all arrive before this
        end
    end
end)

-- The client's own outgoing 0x060 is proof the paste landed in the box. submit()
-- checks await.sent against the word it tried; mismatch/none = the box wasn't open.
windower.register_event('outgoing chunk', function(id, data)
    if await.active and id == 0x060 then
        await.sent = ascii_at(data, 13)
    end
end)

-- CLIENT state: player status (0 = idle, 4 = in event/menu). Lets us tell when
-- the client has returned to idle between sessions.
windower.register_event('status change', function(new, old)
    client_status = new
end)

-- Escape kills all operations immediately (the cancel-aware waits bail at once).
windower.register_event('keyboard', function(dik, pressed)
    if pressed and dik == 1 and hack.running then   -- DIK 1 = Escape
        hack.cancel = true
        out(207, 'escape -- stopping all operations.')
    end
end)

windower.register_event('mouse', function(mtype, x, y)
    -- Do NOT return true here (consuming mouse-down without the up left the game
    -- with a half-pressed button -> stuck camera).
    if mtype == 2 then                          -- left down: act on the clicked line
        if box:hover(x, y) and nlines > 0 then
            local w, h = box:extents()
            if not (w and h and w > 2 * PAD and h > 2 * PAD) then return end
            local line = math.floor((y - settings.pos.y - PAD) / ((h - 2 * PAD) / nlines)) + 1
            local col  = math.floor((x - settings.pos.x - PAD) / ((w - 2 * PAD) / 18)) + 1
            if hit.ctrl and line >= hit.ctrl then
                if hit.stop_c and col >= hit.stop_c[1] and col <= hit.stop_c[2] then
                    hack.cancel = true
                elseif hit.reset_c and col >= hit.reset_c[1] and col <= hit.reset_c[2] then
                    do_reset()
                end                                          -- gap between them: nothing
            elseif hit.start and line >= hit.start then
                start_hack()
            end
        end
    elseif mtype == 3 then                       -- left up: persist a drag
        if settings.pos.x ~= last_saved.x or settings.pos.y ~= last_saved.y then
            last_saved.x, last_saved.y = settings.pos.x, settings.pos.y
            config.save(settings)
        end
    end
end)

windower.register_event('addon command', function(cmd, ...)
    cmd = (cmd or 'help'):lower()
    if cmd == 'start' then
        start_hack()
    elseif cmd == 'stop' then
        hack.cancel = true
        out(207, 'stopping.')
    elseif cmd == 'reset' then
        do_reset()
    elseif cmd == 'debug' then
        debug = not debug
        windower.add_to_chat(207, 'woz: debug ' .. (debug and 'ON' or 'OFF'))
    elseif cmd == 'show' then
        update_display()
    elseif cmd == 'hide' then
        box:hide()
    else
        -- help / h / ? / unrecognized -> full credit + usage (matches cellular)
        windower.add_to_chat(100, help_text)
    end
end)

update_display()
windower.add_to_chat(158, "Loaded \"Wizard of Oz\" (v" .. _addon.version .. ") - At the Bronze Statue, click 'Click to Start', or run //woz start. Additional operations listed in //woz help.")
