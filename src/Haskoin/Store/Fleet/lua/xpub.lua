-- The reads of the cache of extended public keys of a fleet: xpubScript
-- in Haskoin.Store.Fleet.XPub, which says what an entry is and why, after
-- greedy.lua. Nothing here writes an entry: building, moving with the tip,
-- dropping and evicting are decisions made in Haskell
-- (Haskoin.Store.Fleet.XPub.Decide), and the pool keeps the part of each
-- entry that comes from the shared mempool
-- (Haskoin.Store.Fleet.Pool.Decide). A script that failed among the
-- thousands of rows of a build left an entry half written. The one write
-- here is the note that a key was used, a single command.
--
-- ARGV[1] is what to do, ARGV[2] the prefix of the keys, and ARGV[3] the
-- size of a transaction id in bytes. An output is the id of the transaction
-- that made it and four more bytes. A position in a list is a score, as
-- Haskoin.Store.Fleet.XPub.score gives it: lists are ordered by score and,
-- within one score, by the bytes of the member. What an entry keeps for an
-- output is its amount, a space, the length of its address, a space, the
-- address, and the script.
--
-- The reads take the fleet tip that the store answers from, the id of a
-- key, and the number of its addresses in each of its two chains as the
-- caller has them. They answer {'raced'} if the fleet tip is another block,
-- {'miss'} if the cache is not where the tip is, if it does not have the key,
-- or if it has it with other addresses, {'marked'} while a move of the tip
-- is writing the entry in pieces, and {'ok', version, ...}
-- otherwise. A reader that gets 'marked' waits a moment and asks again: it
-- never sees an entry half moved.
--
-- 'bals', 'page': the tip, the id, '1' to note that the key was used or
-- '' not to, the initial gap and the gap. The numbers of addresses are not
-- given: the answer has them. Both work out what a scan of the key reads of
-- the entry (below), and answer {'ok', version, n0, n1, short, had}: the
-- numbers of addresses of the entry in each chain, its lookahead included,
-- short '1' if the lookahead of a chain is less than half the gap, and
-- had '1' if an address that the scan reads has a transaction. 'page',
-- for a page of the lists of the key, ends there. 'bals' adds, for each
-- address that the scan reads, the address, its path followed by its
-- balance in the chain if it has one, and its seven sums in the pool
-- separated by spaces or ''. A path is five bytes: the chain of the key
-- that the address is in, and its number there.
--
-- 'txs', 'outs': the tip, the id, the two numbers, where to start, an
-- offset and how many, 0 for all. Where to start is 'top' and two '';
-- 'score' with a score and ''; or 'at' with a score and the bytes that the
-- members of that score are to be no smaller than. 'txs' gives a
-- transaction and a score for each; 'outs' an output, a score, what is
-- kept for it and the path of its address, leaving out the outputs that
-- the pool spends.
--
-- 'count': the tip, the id and the two numbers. The number of transactions.
--
-- 'have': the id. The two numbers of the entry, whatever block the cache is
-- at: {n0, n1}.
--
-- 'tracked': addresses. A string with '1' for each address that an entry
-- has and '0' for the others.
--
-- An entry that a move of the tip is writing in pieces is marked, and a
-- read of it answers {'marked'} until the move is committed. A move whose
-- store wrote nothing for ten seconds is no move any more: a read of an
-- entry that it marked is a miss, and the build that follows a miss ends
-- the move and drops what it wrote.
--
-- 'size': nothing. The number of entries, and the number of addresses that
-- they have between them: {entries, addresses}.
local what, prefix, tsize = ARGV[1], ARGV[2], tonumber(ARGV[3])
local key = {
  fleet = prefix .. 'fleet:tip',
  tip = prefix .. 'fx:tip',
  prio = prefix .. 'fx:prio',
  level = prefix .. 'fx:level',
  addrs = prefix .. 'fx:addrs',
  of = prefix .. 'fx:of:',
  entry = prefix .. 'fx:e:',
  moving = prefix .. 'fx:moving',
  beat = prefix .. 'fx:beat',
  marked = prefix .. 'fx:marked',
  spender = prefix .. 'pool:spender',
  atx = prefix .. 'pool:atx:',
  aout = prefix .. 'pool:aout:',
  aval = prefix .. 'pool:aval:',
  asum = prefix .. 'pool:asum:'
}

-- whether one string of bytes sorts before another, as Redis sorts the
-- members of a sorted set; the comparison of Lua goes by the locale
local function before(a, b)
  local n = math.min(#a, #b)
  for i = 1, n do
    local x, y = string.byte(a, i), string.byte(b, i)
    if x ~= y then
      return x < y
    end
  end
  return #a < #b
end

-- the number of entries
local function entries()
  return redis.call('ZCARD', key.prio)
end

local function now()
  local t = redis.call('TIME')
  return t[1] * 1000 + math.floor(t[2] / 1000)
end

-- the token of the move of the tip under way, if there is one; a move
-- whose store said nothing for ten seconds is none
local function moving()
  local token = redis.call('GET', key.moving)
  if not token then
    return nil
  end
  if now() - tonumber(redis.call('GET', key.beat) or '0') > 10000 then
    return nil
  end
  return token
end

local function numbers(e)
  local n = redis.call('HMGET', e .. 'meta', 'n0', 'n1')
  return tonumber(n[1] or '0'), tonumber(n[2] or '0')
end

if what == 'have' then
  local n0, n1 = numbers(key.entry .. ARGV[4] .. ':')
  return {n0, n1}
elseif what == 'tracked' then
  local flags = {}
  for i = 4, #ARGV do
    flags[#flags + 1] = tostring(redis.call('EXISTS', key.of .. ARGV[i]))
  end
  return table.concat(flags)
elseif what == 'size' then
  return {entries(), tonumber(redis.call('GET', key.addrs) or '0')}
end

local fleet = redis.call('GET', key.fleet) or ''

-- Where the cache is, is a move of the fleet tip and the block that it went
-- to. A block alone would not do: the tip can leave a block and come back
-- to it, as when a block is reverted and mined again, and a cache that was
-- not brought along would find itself at the tip, with entries that the
-- pool has taken the transactions of that block out of on the way.
local moves = tonumber(redis.call('GET', prefix .. 'fleet:moves') or '0')
local function place(n, block)
  return n .. '@' .. block
end
local here = place(moves, fleet)

-- everything else is for a store that answers from the fleet tip
local tip, id = ARGV[4], ARGV[5]
local e = key.entry .. id .. ':'
if fleet ~= tip then
  return {'raced'}
end

if (redis.call('GET', key.tip) or '') ~= here then
  return {'miss'}
end
-- an entry that a move of the tip is writing is read when it is done
if redis.call('SISMEMBER', key.marked, id) == 1 then
  if moving() then
    return {'marked'}
  end
  return {'miss'}
end
-- A move of the tip marks what its blocks took out of the pool, and the
-- transactions leave after it (pool:leaving, and takeOut in
-- Haskoin.Store.Fleet.Pool.Decide). The entry has the chain at the tip
-- already, and what the pool keeps for its addresses still counts them.
-- So a read of an entry that has one of them answers {'leaving', ...}
-- with those, and reads nothing: the store takes them out and reads
-- again. Every transaction at an address of the entry is in its list,
-- whichever of the chain or the pool it is from.
local leaving = prefix .. 'pool:leaving'
if redis.call('EXISTS', leaving) == 1 then
  local found = {'leaving'}
  if redis.call('ZCARD', e .. 'txs') <= redis.call('HLEN', leaving) then
    for _, t in ipairs(redis.call('ZRANGE', e .. 'txs', 0, -1)) do
      if redis.call('HEXISTS', leaving, t) == 1 then
        found[#found + 1] = t
      end
    end
  else
    for _, t in ipairs(redis.call('HKEYS', leaving)) do
      if redis.call('ZSCORE', e .. 'txs', t) then
        found[#found + 1] = t
      end
    end
  end
  if #found > 1 then
    return found
  end
end
-- every read gives the version of the entry, which each change stamps
local answer = {'ok', redis.call('HGET', e .. 'meta', 'ver') or '0'}

-- 'bals' and 'page': what a scan of the key reads of the entry, worked
-- out from its addresses as Haskoin.Store.Common.scanXPubBals reads a key;
-- {'miss'} if the scan reads an address that the entry lacks, or if an
-- address that it does not read is used. Otherwise the numbers of
-- addresses in each chain, the lookahead (the addresses after the scan)
-- less than half the gap in a chain ('1' or ''), and an address that the
-- scan reads used ('1' or ''). An address is used if the entry keeps a
-- balance for it, which it does only for a balance that is not null, or
-- if the pool has a transaction at it. That is whether its balance with
-- the pool is null, because a balance that is not null always has a
-- transaction, in the chain and in the pool alike; so the pool is asked
-- only about the addresses with no balance kept.
if what == 'bals' or what == 'page' then
  local addrs = redis.call('HGETALL', e .. 'addrs')
  if #addrs == 0 then
    return {'miss'}
  end
  if ARGV[6] ~= '' then
    greedy_use(key.prio, key.level, id, redis.call('HGET', e .. 'meta', 'cost'), false)
  end
  local igap, gap = tonumber(ARGV[7]), tonumber(ARGV[8])
  -- the pool has a summary for an address when one of its transactions
  -- touches it, and those transactions are in the entry, with scores
  -- below zero: most keys have none, and are spared a read for each
  -- address
  local touched = redis.call('ZCOUNT', e .. 'txs', '-inf', '(0') > 0
  -- the chain and the number of an address, from what the entry keeps
  local function place(kept)
    local m, a, b, c, d = string.byte(kept, 1, 5)
    return m, ((a * 256 + b) * 256 + c) * 256 + d
  end
  -- whether each address of each chain is used, by its number; an
  -- address of no chain may be there only if it is unused
  local used, held = {[0] = {}, [1] = {}}, {[0] = 0, [1] = 0}
  for i = 1, #addrs, 2 do
    local kept = addrs[i + 1]
    if #kept >= 5 then
      local m, n = place(kept)
      local u = #kept > 5 or (touched and tonumber(redis.call('HGET', key.asum .. addrs[i], 'txs') or '0') > 0)
      if m > 1 then
        if u then
          return {'miss'}
        end
      elseif used[m][n] ~= nil then
        return {'miss'}
      else
        used[m][n], held[m] = u, held[m] + 1
      end
    end
  end
  for m = 0, 1 do
    for n = 0, held[m] - 1 do
      if used[m][n] == nil then
        return {'miss'}
      end
    end
  end
  -- the scan of a chain: from an address, with the last used before it,
  -- to the gap after the last used one, which it gives; nil if it reads
  -- past the end of the chain
  local function scan(m, n, last)
    while n - 1 - last < gap do
      if n >= held[m] then
        return nil
      end
      if used[m][n] then
        last = n
      end
      n = n + 1
    end
    return last
  end
  -- the first addresses of the first chain are read whole; if none is
  -- used, nothing more
  if igap > held[0] then
    return {'miss'}
  end
  local last0 = -1
  for n = 0, igap - 1 do
    if used[0][n] then
      last0 = n
    end
  end
  -- how many addresses of each chain the scan gives
  local s = {[0] = igap, [1] = 0}
  if last0 >= 0 then
    last0 = scan(0, igap, last0)
    local last1 = scan(1, 0, -1)
    if not last0 or not last1 then
      return {'miss'}
    end
    s = {[0] = math.max(igap, last0 + 1 + gap), [1] = last1 + 1 + gap}
  end
  for m = 0, 1 do
    for n = s[m], held[m] - 1 do
      if used[m][n] then
        return {'miss'}
      end
    end
  end
  local short = held[0] - s[0] < math.floor(gap / 2) or held[1] - s[1] < math.floor(gap / 2)
  for _, v in ipairs({held[0], held[1], short and '1' or '', last0 >= 0 and '1' or ''}) do
    answer[#answer + 1] = tostring(v)
  end
  if what == 'page' then
    return answer
  end
  -- 'bals': each address that the scan gives, with what the entry keeps
  -- for it and its sums in the pool
  for i = 1, #addrs, 2 do
    local a, kept = addrs[i], addrs[i + 1]
    local m, n = 2, 0
    if #kept >= 5 then
      m, n = place(kept)
    end
    if m <= 1 and n < s[m] then
      local sums = ''
      if touched then
        local p = redis.call('HMGET', key.asum .. a,
          'txs', 'paid', 'paidCount', 'spent', 'spentCount', 'both', 'bothCount')
        if p[1] then
          for j = 1, 7 do
            p[j] = p[j] or '0'
          end
          sums = table.concat(p, ' ')
        end
      end
      answer[#answer + 1] = a
      answer[#answer + 1] = kept
      answer[#answer + 1] = sums
    end
  end
  return answer
end

local n0, n1 = numbers(e)
if n0 + n1 == 0 or n0 ~= tonumber(ARGV[6]) or n1 ~= tonumber(ARGV[7]) then
  return {'miss'}
end

if what == 'count' then
  answer[#answer + 1] = tostring(redis.call('ZCARD', e .. 'txs'))
  return answer
end

-- 'txs' and 'outs': the place in the list where the page starts
local zkey = e .. what
local mode, score, bytes = ARGV[8], ARGV[9], ARGV[10]
local offset, many = tonumber(ARGV[11]), tonumber(ARGV[12])
local first = 0
if mode ~= 'top' then
  first = redis.call('ZCOUNT', zkey, '-inf', '(' .. score)
  if mode == 'at' then
    for _, m in ipairs(redis.call('ZRANGEBYSCORE', zkey, score, score)) do
      if before(m, bytes) then
        first = first + 1
      end
    end
  end
end

if what == 'txs' then
  local last = -1
  if many > 0 then
    last = first + offset + many - 1
  end
  local rows = redis.call('ZRANGE', zkey, first + offset, last, 'WITHSCORES')
  for _, row in ipairs(rows) do
    answer[#answer + 1] = row
  end
  return answer
end

-- 'outs': those that the pool spends are left out, before the offset
local found, skipped, size = 0, 0, 64
while many == 0 or found < many do
  local rows = redis.call('ZRANGE', zkey, first, first + size - 1, 'WITHSCORES')
  if #rows == 0 then
    break
  end
  for j = 1, #rows, 2 do
    local o = rows[j]
    if redis.call('HEXISTS', key.spender, o) == 0 then
      if skipped < offset then
        skipped = skipped + 1
      elseif many == 0 or found < many then
        found = found + 1
        answer[#answer + 1] = o
        answer[#answer + 1] = rows[j + 1]
        local kept = redis.call('HGET', e .. 'oval', o)
        answer[#answer + 1] = kept
        -- what is kept: an amount, a space, the length of the address, a
        -- space, the address and the script
        local size, rest = string.match(kept or '', '^%d+ (%d+) (.*)$')
        local at = rest and redis.call('HGET', e .. 'addrs', string.sub(rest, 1, tonumber(size)))
        answer[#answer + 1] = string.sub(at or '', 1, 5)
      end
    end
  end
  first = first + size
  size = math.min(4096, size * 4)
end
return answer
