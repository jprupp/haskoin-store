-- The cache of xpub chain layers (Haskoin.Store.XPub.Layer).
--
-- An entry is one string under <prefix>xb:<id>. Three keys rank the
-- entries: <prefix>xbi, a sorted set of ids by priority; <prefix>xbc, the
-- cost of each id (its number of addresses); <prefix>xbl, the level. The
-- priority of an entry is the level when it was last put or used plus its
-- cost (GreedyDual): the level rises to the priority of each entry that is
-- pushed out, so an entry that is not used falls behind by its cost.
--
-- ARGV: command, prefix, id, then for "put": cost, most entries, entry.
local cmd, prefix, id = ARGV[1], ARGV[2], ARGV[3]
local index, costs, level = prefix .. 'xbi', prefix .. 'xbc', prefix .. 'xbl'

local function priority(cost)
  return tonumber(redis.call('GET', level) or '0') + cost
end

-- a use of an entry that is there: it is as fresh as a new one
if cmd == 'use' then
  local cost = redis.call('HGET', costs, id)
  if cost then
    redis.call('ZADD', index, priority(tonumber(cost)), id)
  end
  return 0
end

-- put an entry: 1 if it is kept, 0 if the cache is full of entries that
-- rank above it. An entry of an id that is there replaces it.
if cmd == 'put' then
  local cost, most, entry = tonumber(ARGV[4]), tonumber(ARGV[5]), ARGV[6]
  local p = priority(cost)
  if not redis.call('ZSCORE', index, id) then
    while redis.call('ZCARD', index) >= most do
      local low = redis.call('ZRANGE', index, 0, 0, 'WITHSCORES')
      if not low[1] or tonumber(low[2]) > p then
        return 0
      end
      redis.call('ZREM', index, low[1])
      redis.call('HDEL', costs, low[1])
      redis.call('DEL', prefix .. 'xb:' .. low[1])
      redis.call('SET', level, low[2])
    end
  end
  redis.call('SET', prefix .. 'xb:' .. id, entry)
  redis.call('HSET', costs, id, cost)
  redis.call('ZADD', index, p, id)
  return 1
end

-- forget an entry: 1 if it was there
if cmd == 'drop' then
  redis.call('ZREM', index, id)
  redis.call('HDEL', costs, id)
  return redis.call('DEL', prefix .. 'xb:' .. id)
end

return redis.error_reply('layer.lua: unknown command')
