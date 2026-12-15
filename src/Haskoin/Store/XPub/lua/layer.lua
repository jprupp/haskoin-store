-- The cache of xpub chain layers (Haskoin.Store.XPub.Layer).
--
-- The layers of an xpub are the fields of one hash, <prefix>xl:<id>: a
-- field named by the 32 bytes of a block's hash holds the layer of that
-- block. A layer is written once and never again. The field "o" lists the
-- blocks whose layers the hash has, oldest written first, 36 bytes each:
-- the height (4 bytes, big-endian) and the hash.
--
-- Every hash has an expiry, which each put sets again. It is the mark that
-- tells Valkey, under a volatile- policy, that the key may be evicted when
-- memory is short; no other key of the store has one. The script writes no
-- key of its own besides the hash, so none is left without the mark.
--
-- The heads of the addresses of a layer (Haskoin.Store.XPub.Heads) are
-- another field of the same hash, named by the hash of the block and one
-- byte, "h". Like a layer, they are written once, and they go with it:
-- they are written only while the layer of their block is there, and
-- dropped whenever it is.
--
-- ARGV: command, prefix, id, then for "put": most layers of an xpub, the
-- seconds of the expiry, height and block (36 bytes), layer; for "heads":
-- the block (32 bytes) and the heads.
local cmd, prefix, id = ARGV[1], ARGV[2], ARGV[3]

-- put a layer, and set the expiry of the hash, also when the layer is
-- there: another store wrote it, and this request renews the mark. A layer
-- that is there stays as it is. If Valkey has no memory, the first write
-- fails before anything is written.
if cmd == 'put' then
  local keep, ttl, at, layer = tonumber(ARGV[4]), tonumber(ARGV[5]), ARGV[6], ARGV[7]
  local key = prefix .. 'xl:' .. id
  if redis.call('HSETNX', key, string.sub(at, 5), layer) == 1 then
    local order = (redis.call('HGET', key, 'o') or '') .. at
    while #order > keep * 36 do
      redis.call('HDEL', key, string.sub(order, 5, 36), string.sub(order, 5, 36) .. 'h')
      order = string.sub(order, 37)
    end
    redis.call('HSET', key, 'o', order)
  end
  redis.call('EXPIRE', key, ttl)
  return 1
end

-- put the heads of a layer that is there: 1 if the cache has them now, 0 if
-- it has no layer of the block. Heads that are there stay as they are, and
-- the key keeps its expiry.
if cmd == 'heads' then
  local key, block = prefix .. 'xl:' .. id, ARGV[4]
  if redis.call('HEXISTS', key, block) == 0 then
    return 0
  end
  redis.call('HSETNX', key, block .. 'h', ARGV[5])
  return 1
end

return redis.error_reply('layer.lua: unknown command')
