-- One line per live key: sha1(type, canonical value, absolute expiry) and the key.
-- Canonical: hash fields and set members sorted, so the internal encoding
-- (listpack vs hashtable) of an equal value never changes the digest.
local function flat(t, out)
  for _, v in ipairs(t) do
    if type(v) == "table" then flat(v, out) else out[#out + 1] = tostring(v) end
  end
  return out
end
local function canon(k)
  local t = redis.call("TYPE", k).ok
  local v
  if t == "string" then v = redis.call("GET", k)
  elseif t == "hash" then
    local h, p = redis.call("HGETALL", k), {}
    for i = 1, #h, 2 do p[#p + 1] = h[i] .. "\0" .. h[i + 1] end
    table.sort(p); v = table.concat(p, "\1")
  elseif t == "set" then
    local s = redis.call("SMEMBERS", k); table.sort(s); v = table.concat(s, "\1")
  elseif t == "zset" then v = table.concat(redis.call("ZRANGE", k, 0, -1, "WITHSCORES"), "\1")
  elseif t == "list" then v = table.concat(redis.call("LRANGE", k, 0, -1), "\1")
  elseif t == "stream" then v = table.concat(flat(redis.call("XRANGE", k, "-", "+"), {}), "\1")
  else return nil end
  return t .. "\2" .. v .. "\2" .. redis.call("PEXPIRETIME", k)
end
-- KEYS, not SCAN: SCAN returned incomplete key sets on these servers. The
-- script runs on a frozen replica or a closed primary, so blocking is fine.
local out = {}
for _, k in ipairs(redis.call("KEYS", "*")) do
  local c = canon(k)
  if c then out[#out + 1] = redis.sha1hex(c) .. " " .. redis.call("PEXPIRETIME", k) .. " " .. k end
end
return out
