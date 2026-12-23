-- What every read of the shared mempool shares: the keys of the pool, and
-- the one rule of what a reader sees of it. Put before read.lua
-- (Haskoin.Store.Fleet.Redis) and tree.lua (Haskoin.Store.XPub.Tree).
-- Haskoin.Store.Fleet.Pool.Layout says how the pool lies in Redis and why.
--
-- A reader names a version of the pool, and sees each transaction whose
-- life says that it was in the pool at that version: an odd number of the
-- versions of its life, at which it was born and died in turn, are at or
-- below it ('alive', the rule of Haskoin.Store.Fleet.Pool.Layout.alive).
-- Nothing is overwritten or deleted between two blocks, so a version reads
-- the same whatever the keeper wrote after it.
local pool = {}

function pool.keys(prefix)
  return {
    tx = prefix .. 'pool:tx',
    life = prefix .. 'pool:life',
    addr = prefix .. 'pool:addr',
    cat = prefix .. 'pool:cat',
    spent = prefix .. 'pool:spent',
    time = prefix .. 'pool:time',
    ids = prefix .. 'pool:ids',
    addrs = prefix .. 'pool:addrs',
    published = prefix .. 'pool:published',
    floor = prefix .. 'pool:floor',
    tips = prefix .. 'pool:tips',
    epoch = prefix .. 'pool:epoch',
    changed = prefix .. 'pool:changed',
    memo = prefix .. 'pool:memo'
  }
end

-- The version of the pool that a read reads, given the block of the tip
-- that its request answers from and the version that the request took,
-- with the word of the counter, or two '' for the first read of the
-- request: the answer so far, {'ok', word, version}, the version, and the
-- starts of the tips (pool:tips, '' for none) read in the same call; or
-- the answer alone, {'raced'} or {'gone'}, and no version. One MGET reads
-- all it needs: each call out of the script costs more than a key.
--
-- A first read takes the version that the keeper published, if the fleet
-- tip is still the block of the request: the tip and that version are
-- published together, so the pool at that version goes with that block.
-- A later read reads the version that the first took, whatever the tip
-- is by then, as long as it can still be read: the counter is the same
-- one (a Redis that lost its data counts again under another word), and
-- the clean-up may not yet have taken anything that was in the pool then.
function pool.pin(k, prefix, tip, epoch, version)
  if version == '' then
    local got = redis.call('MGET', k.epoch, prefix .. 'fleet:tip', k.published, k.tips)
    if (got[2] or '') ~= tip then
      return {'raced'}, nil
    end
    local v = tonumber(got[3] or '0')
    return {'ok', got[1] or '', tostring(v)}, v, got[4] or ''
  end
  local got = redis.call('MGET', k.epoch, k.floor, k.tips)
  local word = got[1] or ''
  local v = tonumber(version)
  -- version 0 of any counter is a pool with nothing in it: the only one
  -- that a request can take before the first word is drawn
  if (word ~= epoch and not (epoch == '' and v == 0)) or v < tonumber(got[2] or '0') then
    return {'gone'}, nil
  end
  return {'ok', word, version}, v, got[3] or ''
end

-- whether a transaction of a life, as pool:life keeps it, is in the pool at
-- a version
function pool.alive(life, v)
  if not life then
    return false
  end
  -- most transactions were born once and never died
  local once = tonumber(life)
  if once then
    return once <= v
  end
  local n = 0
  for w in string.gmatch(life, '%d+') do
    if tonumber(w) > v then
      break
    end
    n = n + 1
  end
  return n % 2 == 1
end

-- the transactions among some that are in the pool at a version: a table
-- with true for each of them
function pool.living(k, ids, v)
  local seen = {}
  for i = 1, #ids, 1000 do
    local part = {}
    for j = i, math.min(i + 999, #ids) do
      part[#part + 1] = ids[j]
    end
    local lives = redis.call('HMGET', k.life, unpack(part))
    for j = 1, #part do
      if pool.alive(lives[j], v) then
        seen[part[j]] = true
      end
    end
  end
  return seen
end

-- the bound of ZRANGEBYLEX below which are all the members that start with
-- some bytes, and none after them
function pool.upto(p)
  local q = string.gsub(p, '\255+$', '')
  if q == '' then
    return '+'
  end
  return '(' .. string.sub(q, 1, -2) .. string.char(string.byte(q, -1) + 1)
end

-- the bytes of the address or the category of a posting, with their length
function pool.prefix(key)
  return string.char(math.floor(#key / 256), #key % 256) .. key
end

-- the transaction of a posting: after the key and the time
function pool.posted(m, tsize)
  local at = 2 + string.byte(m, 1) * 256 + string.byte(m, 2) + 8
  return string.sub(m, at + 1, at + tsize)
end

-- the members of a sorted set from a bound up to another, in their order,
-- whose transaction ('of') is in the pool at a version: so many at most, or
-- all of them for 0. It reads on until it has them, past what is not in
-- the pool any more.
function pool.range(k, zkey, from, upto, many, v, of)
  local found = {}
  local min = from
  local size = math.max(many, 16)
  while true do
    local rows
    if many > 0 then
      rows = redis.call('ZRANGEBYLEX', zkey, min, upto, 'LIMIT', 0, size)
    else
      rows = redis.call('ZRANGEBYLEX', zkey, min, upto)
    end
    if #rows == 0 then
      break
    end
    local ids = {}
    for i, m in ipairs(rows) do
      ids[i] = of(m)
    end
    local live = pool.living(k, ids, v)
    for i, m in ipairs(rows) do
      if live[ids[i]] then
        found[#found + 1] = m
        if many > 0 and #found >= many then
          return found
        end
      end
    end
    if many == 0 or #rows < size then
      break
    end
    min = '(' .. rows[#rows]
    size = math.min(size * 4, 4096)
  end
  return found
end

-- every posting of an address or a category in the pool at a version
function pool.postings(k, zkey, key, v, tsize)
  local p = pool.prefix(key)
  return pool.range(k, zkey, '[' .. p, pool.upto(p), 0, v, function(m)
    return pool.posted(m, tsize)
  end)
end

-- what spends an output in the pool at a version: the member of pool:spent,
-- or nil
function pool.spender(k, o, v, tsize)
  local osize = tsize + 4
  local found = pool.range(k, k.spent, '[' .. o, pool.upto(o), 1, v, function(m)
    return string.sub(m, osize + 1, osize + tsize)
  end)
  return found[1]
end
