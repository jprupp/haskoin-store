-- What a store reads from the shared mempool of its fleet: readScript in
-- Haskoin.Store.Fleet.Redis, after pool.lua. Haskoin.Store.Fleet.Pool.Write
-- writes what this reads, and Haskoin.Store.Fleet.Pool.Layout says how it
-- lies. Nothing here adds anything up: the store folds what it reads.
--
-- ARGV[1] is what to read, ARGV[2] the prefix of the keys, ARGV[3] the size
-- of a transaction id in bytes, and ARGV[4] to ARGV[6] the state that the
-- request answers from: the block of the fleet tip whose view it reads
-- the chain from, and the version of the pool that it reads with the word
-- of the counter of versions (pool:epoch), or two '' for its first read
-- of the pool (pool.pin, in pool.lua). Every answer is {'ok', word,
-- version, ...}, with the version that the read read, which the request
-- gives to all its other reads, so that they all see one state of the
-- pool; or {'raced'} if a first read finds the fleet tip at another
-- block, or {'gone'} if the version cannot be read any more. The request
-- is then answered again from the state of now.
--
-- 'sums': 'a' and addresses, or 'c' and categories of tokens; the letter
-- of a fold that the store keeps (pool:memo), or '' for none; then the
-- addresses or the categories. For each: '=' and the fold, if one is kept
-- under the version of its last change (pool:changed), at or below the
-- version of the read, and the version at which the tip of the read began
-- (pool:tips); or those two versions, separated by a space ('' if there is
-- no change at or below the read), how many postings it has, and the
-- postings. Each of those is preceded by the place of its key among the
-- keys, from 0, in decimal. Addresses are asked first of pool:addrs, the
-- set of those with a posting at any version, many at a time: one that is
-- not in it has no change and no posting, and is not answered at all (the
-- store knows what it would have been). Categories are all answered.
--
-- 'remember', which takes no state: for each four arguments, a field of
-- pool:changed, the two versions that 'sums' gave, a field of pool:memo
-- and a fold. The fold is kept if the first version is still the last
-- change of the field, and dropped otherwise: it would be of a state that
-- no reader reads any more.
--
-- 'ranges': the letter of a fold, as for 'sums', how many postings, 0 for
-- all, then addresses: 'sums' of the addresses, and for each whose fold
-- is kept, after it, how many of its newest postings follow and those,
-- as 'range' gives them from the newest. Where the fold is not kept the
-- postings that 'sums' gives are all of them, newest first. For the
-- members of a wallet, which a request reads in one call
-- (poolWallet in Haskoin.Store.Fleet.Redis).
--
-- 'range': 'a' for an address or 'c' for a category, the address or the
-- category, where to start, after its bytes in a posting (the time upside
-- down and a transaction), or '', and how many, 0 for all. Its postings
-- from there, in their order.
--
-- 'spenders': outputs. For each, the transaction that spends it and the
-- number of its input that does, or two ''.
--
-- 'bodies': transactions, of the pool or not. For each: its record or '',
-- the number of its outputs that the pool spends, and for each of those
-- the output, the transaction that spends it and the number of its input
-- that does.
--
-- 'records': transactions, of the pool or not. For each: its record or
-- '', and nothing of what spends it: for a put, which needs only the
-- outputs of the parents that it spends from; 'bodies' would read the
-- members of pool:spent for every output of each parent.
--
-- 'living': transactions. For each, '1' if the pool has it, or ''.
--
-- 'touched': addresses. For each, '1' if pool:addrs has it, or ''. The set
-- may have one with no posting at the version of the read, and lacks none
-- that has one: the clean-up, which alone takes an address from it, has
-- not passed a version that can still be read.
--
-- 'page': an id that an earlier page of the same state ended with, or ''
-- for the start, and how many, 1 at least. The ids of the transactions of
-- the pool after it, from the newest and by id downwards within a second,
-- at most so many, joined in one string: fewer only at the end. One string,
-- for Redis takes as long to answer a string for each id as to find them.
-- An id that a page gave keeps its place among the others for as long as
-- its state can be read: its time is written once, at its first birth, and
-- only the clean-up takes it away, once no state that has it can be read.
--
-- 'ids': some bytes. The transactions whose id starts with them.
--
-- 'after': an id, or '' for the first, and how many. The ids of the
-- transactions of the pool after it, in the order of their bytes, at most
-- so many: the pieces of a list of the whole pool, each one short call
-- (poolIds in Haskoin.Store.Fleet.Redis).
local what, prefix, tsize = ARGV[1], ARGV[2], tonumber(ARGV[3])
local osize = tsize + 4
local k = pool.keys(prefix)
if what == 'remember' then
  for i = 4, #ARGV, 4 do
    -- the version of the last change, before the start of the tip
    if redis.call('HGET', k.changed, ARGV[i]) == string.match(ARGV[i + 1], '^%d+') then
      redis.call('HSET', k.memo, ARGV[i + 2], ARGV[i + 1] .. ' ' .. ARGV[i + 3])
    end
  end
  return {}
end
local answer, v, tips = pool.pin(k, prefix, ARGV[4], ARGV[5], ARGV[6])
if not v then
  return answer
end

local function split(s, n)
  local items = {}
  for i = 1, #s, n do
    items[#items + 1] = string.sub(s, i, i + n - 1)
  end
  return items
end

local function posted(m)
  return pool.posted(m, tsize)
end

-- the version at which the tip of the request began: the newest start of
-- a tip at or below it, or 0 before the first move of a tip; worked out
-- once, and only for a read that needs it
local started
local function tipStart()
  if started then
    return started
  end
  local start = 0
  for w in string.gmatch(tips, '%d+') do
    local t = tonumber(w)
    if t <= v and t > start then
      start = t
    end
  end
  started = start
  return start
end
-- the addresses of ARGV from a place on that no posting was ever put for,
-- by their place (a call takes few arguments: at most 4,000 at a time)
local function absentFrom(first)
  local absent = {}
  local step = 4000
  for from = first, #ARGV, step do
    local members = redis.call('SMISMEMBER', k.addrs, unpack(ARGV, from, math.min(from + step - 1, #ARGV)))
    for j, m in ipairs(members) do
      if m == 0 then
        absent[from + j - 1] = true
      end
    end
  end
  return absent
end
-- the answer of 'sums' for one key, its place given: true if its fold is
-- kept and was given
local function sumsOf(place, kind, fold, key, zkey)
  answer[#answer + 1] = tostring(place)
  -- the fold is the same at every version of one tip from the last
  -- change on: a transaction dies unmarked only where a tip begins
  local last = redis.call('HGET', k.changed, kind .. key)
  if last and tonumber(last) <= v then
    last = last .. ' ' .. tipStart()
  else
    last = ''
  end
  local kept = false
  if fold ~= '' and last ~= '' then
    kept = redis.call('HGET', k.memo, fold .. kind .. key)
  end
  if kept and string.sub(kept, 1, #last + 1) == last .. ' ' then
    answer[#answer + 1] = '='
    answer[#answer + 1] = string.sub(kept, #last + 2)
    return true
  end
  local found = pool.postings(k, zkey, key, v, tsize)
  answer[#answer + 1] = last
  answer[#answer + 1] = tostring(#found)
  for _, m in ipairs(found) do
    answer[#answer + 1] = m
  end
  return false
end
if what == 'sums' then
  local kind, fold = ARGV[7], ARGV[8]
  local zkey = k.addr
  if kind == 'c' then
    zkey = k.cat
  end
  local absent = {}
  if kind == 'a' then
    absent = absentFrom(9)
  end
  for i = 9, #ARGV do
    if not absent[i] then
      sumsOf(i - 9, kind, fold, ARGV[i], zkey)
    end
  end
elseif what == 'ranges' then
  local fold, many = ARGV[7], tonumber(ARGV[8])
  local absent = absentFrom(9)
  for i = 9, #ARGV do
    if not absent[i] and sumsOf(i - 9, 'a', fold, ARGV[i], k.addr) then
      local p = pool.prefix(ARGV[i])
      local found = pool.range(k, k.addr, '[' .. p, pool.upto(p), many, v, posted)
      answer[#answer + 1] = tostring(#found)
      for _, m in ipairs(found) do
        answer[#answer + 1] = m
      end
    end
  end
elseif what == 'range' then
  local zkey = k.addr
  if ARGV[7] == 'c' then
    zkey = k.cat
  end
  local p = pool.prefix(ARGV[8])
  for _, m in ipairs(pool.range(k, zkey, '[' .. p .. ARGV[9], pool.upto(p), tonumber(ARGV[10]), v, posted)) do
    answer[#answer + 1] = m
  end
elseif what == 'spenders' then
  for _, o in ipairs(split(ARGV[7], osize)) do
    local m = pool.spender(k, o, v, tsize)
    if m then
      answer[#answer + 1] = string.sub(m, osize + 1, osize + tsize)
      answer[#answer + 1] = tostring(struct.unpack('>I4', m, osize + tsize + 1))
    else
      answer[#answer + 1] = ''
      answer[#answer + 1] = ''
    end
  end
elseif what == 'bodies' then
  local ids = split(ARGV[7], tsize)
  local live = pool.living(k, ids, v)
  for _, t in ipairs(ids) do
    if live[t] then
      local r = redis.call('HGET', k.tx, t)
      if not r then
        return redis.error_reply('A transaction of the pool without its record')
      end
      answer[#answer + 1] = r
    else
      answer[#answer + 1] = ''
    end
    -- what spends its outputs: the members of pool:spent of its outputs
    -- whose spender is in the pool
    local spent = pool.range(k, k.spent, '[' .. t, pool.upto(t), 0, v, function(m)
      return string.sub(m, osize + 1, osize + tsize)
    end)
    answer[#answer + 1] = tostring(#spent)
    for _, m in ipairs(spent) do
      answer[#answer + 1] = string.sub(m, 1, osize)
      answer[#answer + 1] = string.sub(m, osize + 1, osize + tsize)
      answer[#answer + 1] = tostring(struct.unpack('>I4', m, osize + tsize + 1))
    end
  end
elseif what == 'living' then
  local ids = split(ARGV[7], tsize)
  local live = pool.living(k, ids, v)
  for _, t in ipairs(ids) do
    answer[#answer + 1] = live[t] and '1' or ''
  end
elseif what == 'touched' then
  local absent = absentFrom(7)
  for i = 7, #ARGV do
    answer[#answer + 1] = absent[i] and '' or '1'
  end
elseif what == 'records' then
  local ids = split(ARGV[7], tsize)
  local live = pool.living(k, ids, v)
  for _, t in ipairs(ids) do
    if live[t] then
      local r = redis.call('HGET', k.tx, t)
      if not r then
        return redis.error_reply('A transaction of the pool without its record')
      end
      answer[#answer + 1] = r
    else
      answer[#answer + 1] = ''
    end
  end
elseif what == 'page' then
  local after, many = ARGV[7], tonumber(ARGV[8])
  local at = 0
  if after ~= '' then
    local rank = redis.call('ZREVRANK', k.time, after)
    if not rank then
      return redis.error_reply('A page of the pool after a transaction that it does not list')
    end
    at = rank + 1
  end
  -- The newest rows may be too new for this view, and then a page lacks a
  -- few: the next read asks for those that it lacks, not for a page again.
  -- What it asks for at least grows, for a view far behind.
  local found, size, least = {}, math.max(many, 16), 16
  while #found < many do
    local rows = redis.call('ZREVRANGE', k.time, at, at + size - 1)
    local live = pool.living(k, rows, v)
    for _, t in ipairs(rows) do
      if live[t] and #found < many then
        found[#found + 1] = t
      end
    end
    if #rows < size then
      break
    end
    at = at + size
    size = math.min(math.max(many - #found, least), 4096)
    least = least * 4
  end
  answer[#answer + 1] = table.concat(found)
elseif what == 'after' then
  local from = '-'
  if ARGV[7] ~= '' then
    from = '(' .. ARGV[7]
  end
  local found = pool.range(k, k.ids, from, '+', tonumber(ARGV[8]), v, function(m)
    return m
  end)
  for _, t in ipairs(found) do
    answer[#answer + 1] = t
  end
elseif what == 'ids' then
  local found = pool.range(k, k.ids, '[' .. ARGV[7], pool.upto(ARGV[7]), 0, v, function(m)
    return m
  end)
  for _, t in ipairs(found) do
    answer[#answer + 1] = t
  end
end
return answer
