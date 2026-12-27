#!/usr/bin/lua

local nixio = require "nixio"

local path = arg[1]
local mode = arg[2] or "breathe"
if not path then
    io.stderr:write(
        "usage: fanctl-led-breathe.lua /sys/class/gpio/gpioN/value [breathe|heartbeat|triple]\n"
    )
    os.exit(1)
end

-- Один кадр длится 10 мс (100 Гц). Огибающая состоит из 80 уровней,
-- каждый удерживается 20 мс. Косинусная кривая с гамма-коррекцией
-- воспринимается глазом заметно плавнее линейного изменения duty cycle.
local frame_us = 10000
local repeats = 2
local steps = 80
local min_on_us = 200
local max_on_us = 9500
local gamma = 2.0

local levels_us = {}
for step = 0, steps - 1 do
    local phase = 2 * math.pi * step / steps
    local envelope = (1 - math.cos(phase)) / 2
    local corrected = envelope ^ gamma
    levels_us[#levels_us + 1] = math.floor(
        min_on_us + (max_on_us - min_on_us) * corrected + 0.5
    )
end

local heartbeat_first_us = {
    300, 700, 1500, 2800, 4600, 6500, 8000,
    6500, 4600, 2800, 1500, 700, 300
}
local heartbeat_second_us = {
    300, 800, 1800, 3400, 5600, 7800, 9500,
    7800, 5600, 3400, 1800, 800, 300
}

local value = assert(io.open(path, "w"))

local function write_value(v)
    value:seek("set", 0)
    value:write(v)
    value:flush()
end

local function sleep_us(us)
    nixio.nanosleep(0, us * 1000)
end

local function pwm_frame(on_us)
    write_value("1")
    sleep_us(on_us)
    write_value("0")
    sleep_us(frame_us - on_us)
end

local function heartbeat_pulse(levels)
    for _, on_us in ipairs(levels) do
        pwm_frame(on_us)
    end
end

if mode == "heartbeat" then
    -- Две быстрые плавные вспышки: вторая немного ярче, затем пауза.
    while true do
        heartbeat_pulse(heartbeat_first_us)
        sleep_us(80000)
        heartbeat_pulse(heartbeat_second_us)
        sleep_us(650000)
    end
elseif mode == "breathe" then
    while true do
        for _, on_us in ipairs(levels_us) do
            for _ = 1, repeats do
                pwm_frame(on_us)
            end
        end
    end
elseif mode == "triple" then
    -- Режим "белого списка": три коротких вспышки — пауза — три коротких вспышки.
    while true do
        for _ = 1, 3 do
            write_value("1")
            sleep_us(120000)
            write_value("0")
            sleep_us(120000)
        end
        sleep_us(800000)
    end
else
    io.stderr:write("unknown LED mode: " .. mode .. "\n")
    os.exit(2)
end
