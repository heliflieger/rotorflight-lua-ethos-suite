-- Schema for the MSP_TX_INFO command (cmd 187, read-only) -- the flight controller's radio-link
-- status and whether its clock is set (#3061).
--
-- Field order and meaning are confirmed against rotorflight-firmware's own wire handler
-- (src/main/msp/msp.c, MSP_TX_INFO case): byte 1 is the RSSI source, byte 2 is 1 when the flight
-- controller's date and time are set, and 0 when they are not (or not supported, which the firmware
-- reports with a different value, so anything but 1 is "not set" here).
--
-- The connection sets the clock (lib/msp_handshake.lua, buildRtcSyncMessage) and a restart of the
-- flight controller clears it, so the save can tell that a restart happened in between.
--
-- Read-only: MSP_TX_INFO has no MSP_SET_TX_INFO counterpart in this codec (MSP_SET_TX_INFO sets the
-- RSSI source, which the suite does not use here). No buildWriteMessage().

-- Self-caches via package.loaded, as the other codecs in lib/ do.
if package.loaded["rfsuite.lib.msp_tx_info"] then
  return package.loaded["rfsuite.lib.msp_tx_info"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local mspcodec = requireModule("lib/mspcodec.lua")

local READ_COMMAND = 187

-- The value of byte 2 when the flight controller's clock is set.
local CLOCK_SET = 1

local msp_tx_info = {
  READ_COMMAND = READ_COMMAND,
  CLOCK_SET = CLOCK_SET,
}

-- Decodes a reply: { rssiSource = U8, clockSet = U8 }.
function msp_tx_info.decode(buf)
  buf.offset = 1
  return {
    rssiSource = mspcodec.readU8(buf),
    clockSet = mspcodec.readU8(buf),
  }
end

-- Builds a ready-to-publish message for lib/bus.lua's "msp.request" topic. `onData(data)` gets the
-- decoded table, `onError(reason)` (optional) a failure. A flight controller without MSP_TX_INFO
-- answers with an error; the caller decides what that means.
function msp_tx_info.buildReadMessage(onData, onError)
  return {
    command = READ_COMMAND,
    processReply = function(_, buf)
      onData(msp_tx_info.decode(buf))
    end,
    errorHandler = onError,
    -- The simulator: rssi source 0, clock set, so a save in the simulator is not taken for a restart.
    simulatorResponse = {0, CLOCK_SET},
  }
end

package.loaded["rfsuite.lib.msp_tx_info"] = msp_tx_info
return msp_tx_info
