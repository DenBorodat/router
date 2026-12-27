#!/usr/bin/lua

local nixio = require "nixio"

local path = arg[1]
local hold_seconds = tonumber(arg[2]) or 5
local triple_window_ms = tonumber(arg[3]) or 1500

if not path then
    io.stderr:write(
        "usage: fanctl-button.lua /sys/class/gpio/gpioN/value [hold_seconds] [triple_window_ms]\n"
    )
    os.exit(1)
end

local poll_ms = 20
local debounce_ms = 60
local debounce_ticks = math.floor(debounce_ms / poll_ms)
local hold_ticks = math.floor(hold_seconds * 1000 / poll_ms)
local triple_window_ticks = math.floor(triple_window_ms / poll_ms)

local value = assert(io.open(path, "r"))

local function read_pressed()
    value:seek("set", 0)
    local v = value:read("*l")
    return v == "0" -- кнопка замыкает GPIO на GND
end

local function sleep_tick()
    nixio.nanosleep(0, poll_ms * 1000000)
end

local function log(message)
    os.execute("logger -t fanctl-button " .. string.format("%q", message))
end

local stable = read_pressed()
local candidate = stable
local candidate_ticks = 0
local press_ticks = 0
local short_count = 0
local short_window_left = 0
local long_triggered = false

while true do
    local sample = read_pressed()

    if sample == candidate then
        candidate_ticks = candidate_ticks + 1
    else
        candidate = sample
        candidate_ticks = 1
    end

    if candidate ~= stable and candidate_ticks >= debounce_ticks then
        stable = candidate

        if stable then
            press_ticks = 0
            long_triggered = false
        else
            if not long_triggered then
                short_count = short_count + 1
                short_window_left = triple_window_ticks

                if short_count >= 3 then
                    log("три коротких нажатия: перезагрузка системы")
                    os.execute("/sbin/reboot")
                    os.exit(0)
                end
            end
        end
    end

    if stable then
        press_ticks = press_ticks + 1
        if not long_triggered and press_ticks >= hold_ticks then
            long_triggered = true
            short_count = 0
            short_window_left = 0
            log("кнопка удерживалась " .. hold_seconds .. " секунд: выключение системы")
            os.execute("/sbin/poweroff")
            os.exit(0)
        end
    elseif short_window_left > 0 then
        short_window_left = short_window_left - 1
        if short_window_left == 0 then
            -- Одно или два коротких нажатия намеренно игнорируются.
            short_count = 0
        end
    end

    sleep_tick()
end
