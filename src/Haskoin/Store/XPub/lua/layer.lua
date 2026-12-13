-- The cache of xpub chain layers (Haskoin.Store.XPub.Layer).
--
-- The layers of an xpub are the fields of one hash, <prefix>xl:<id>: a
-- field named by the 32 bytes of a block's hash holds the layer of that
-- block. A layer is written once and never again. The field "o" lists the
-- blocks whose layers the hash has, oldest written first, 36 bytes each:
-- the height (4 bytes, big-endian) and the hash.
--
-- Three keys rank the xpubs: <prefix>xli, a sorted set of ids by priority;
-- <prefix>xlc, the cost of each id (its number of addresses); <prefix>xll,
-- the level. The priority of an xpub is the level when it was last put or
-- used plus its cost (GreedyDual): the level rises to the priority of each
-- xpub that is pushed out, so one that is not used falls behind by its
-- cost.
--
-- The heads of the addresses of a layer (Haskoin.Store.XPub.Heads) are
-- another field of the same hash, named by the hash of the block and one
-- byte, "h". Like a layer, they are written once, and they go with it:
-- they are written only while the layer of their block is there, and
-- dropped whenever it is. They are not counted in the cost of the xpub.
--
-- ARGV: command, prefix, id, then for "put": cost, most xpubs, most layers
-- of an xpub, height and block (36 bytes), layer; for "heads": the block
-- (32 bytes) and the heads.
local cmd, prefix, id = ARGV[1], ARGV[2], ARGV[3]
local index, costs, level = prefix .. 'xli', prefix .. 'xlc', prefix .. 'xll'

local function priority(cost)
  return tonumber(redis.call('GET', level) or '0') + cost
end

-- a use of an xpub that is there: it is as fresh as a new one
if cmd == 'use' then
  local cost = redis.call('HGET', costs, id)
  if cost then
    redis.call('ZADD', index, priority(tonumber(cost)), id)
  end
  return 0
end

-- put a layer: 1 if the cache has the xpub now, 0 if it is full of xpubs
-- that rank above it. A layer that is there stays as it is.
if cmd == 'put' then
  local cost, most, keep, at, layer = tonumber(ARGV[4]), tonumber(ARGV[5]), tonumber(ARGV[6]), ARGV[7], ARGV[8]
  local p = priority(cost)
  if not redis.call('ZSCORE', index, id) then
    while redis.call('ZCARD', index) >= most do
      local low = redis.call('ZRANGE', index, 0, 0, 'WITHSCORES')
      if not low[1] or tonumber(low[2]) > p then
        return 0
      end
      redis.call('ZREM', index, low[1])
      redis.call('HDEL', costs, low[1])
      redis.call('DEL', prefix .. 'xl:' .. low[1])
      redis.call('SET', level, low[2])
    end
  end
  local key = prefix .. 'xl:' .. id
  if redis.call('HSETNX', key, string.sub(at, 5), layer) == 1 then
    local order = (redis.call('HGET', key, 'o') or '') .. at
    while #order > keep * 36 do
      redis.call('HDEL', key, string.sub(order, 5, 36), string.sub(order, 5, 36) .. 'h')
      order = string.sub(order, 37)
    end
    redis.call('HSET', key, 'o', order)
  end
  redis.call('HSET', costs, id, cost)
  redis.call('ZADD', index, p, id)
  return 1
end

-- put the heads of a layer that is there: 1 if the cache has them now, 0 if
-- it has no layer of the block. Heads that are there stay as they are.
if cmd == 'heads' then
  local key, block = prefix .. 'xl:' .. id, ARGV[4]
  if redis.call('HEXISTS', key, block) == 0 then
    return 0
  end
  redis.call('HSETNX', key, block .. 'h', ARGV[5])
  return 1
end

-- forget an xpub: 1 if it was there
if cmd == 'drop' then
  redis.call('ZREM', index, id)
  redis.call('HDEL', costs, id)
  return redis.call('DEL', prefix .. 'xl:' .. id)
end

return redis.error_reply('layer.lua: unknown command')
