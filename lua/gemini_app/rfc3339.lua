-- Milliseconds since the epoch for an RFC 3339 timestamp such as
-- "2026-02-09T00:00:00+00:00", by the proleptic Gregorian calendar, so the
-- result does not depend on the locale or the time zone of the machine.
local function epoch_ms(rfc3339)
  if type(rfc3339) ~= "string" then
    return nil
  end
  local y, m, d, h, min, s = rfc3339:match("^(%d+)-(%d+)-(%d+)[Tt](%d+):(%d+):(%d+)")
  if not y then
    return nil
  end
  y, m, d, h, min, s = tonumber(y), tonumber(m), tonumber(d), tonumber(h), tonumber(min), tonumber(s)
  local sign, offset_h, offset_m = rfc3339:match("([%+%-])(%d+):(%d+)$")
  local offset = 0
  if sign then
    offset = (tonumber(offset_h) * 3600 + tonumber(offset_m) * 60) * (sign == "-" and -1 or 1)
  end
  y, m, d, h, min, s = y - (m <= 2 and 1 or 0), m, d, h, min, s
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  return (days * 86400 + h * 3600 + min * 60 + s - offset) * 1000
end

return epoch_ms
