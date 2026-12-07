-- The reads of the cache of extended public keys of a fleet: xpubScript
-- in Haskoin.Store.Fleet.XPub, which says what an entry is and why, after
-- greedy.lua and pool.lua. Nothing here writes an entry: building, moving
-- with the tip, dropping and evicting are decisions made in Haskell
-- (Haskoin.Store.Fleet.XPub.Decide). An entry holds what the chain has at
-- its addresses; what the shared mempool adds is read with it, at the
-- version of the pool of the request (pool.lua), and the Haskell makes
-- the sums and the lists of it. A script that failed among the thousands
-- of rows of a build left an entry half written. The one write here is
-- the note that a key was used, a single command.
--
-- ARGV[1] is what to do, ARGV[2] the prefix of the keys, and ARGV[3] the
-- size of a transaction id in bytes. An output is the id of the transaction
-- that made it and four more bytes. A position in a list is a score, as
-- Haskoin.Store.Fleet.XPub.score gives it: lists are ordered by score and,
-- within one score, by the bytes of the member. What an entry keeps for an
-- output is its amount, a space, the length of its address, a space, the
-- address, and the script.
--
-- The reads of an entry take the state that the store answers from: the
-- fleet tip, and the word and the version of the pool, or two '' (pool.pin
-- in pool.lua); then the id of a key. They answer {'raced'} if the fleet
-- tip is another block and {'gone'} if the version cannot be read any
-- more; otherwise {'ok', word, version, ...}, with the version of the
-- pool that the read read, and then: 'miss' if the cache is not where the
-- tip is, if it does not have the key, or if it has it with other
-- addresses, and for 'bals' and 'page' the bytes at which a build of the
-- key was last refused as too large, if one was; 'moved' if 'txs', 'outs' or 'count' finds other numbers of
-- addresses than the request read first, since a build added some, and
-- the request is answered again; 'marked' while a move of the tip is
-- writing the entry in pieces; and 'hit' with the version of the entry
-- and the rest. A reader
-- that gets 'marked' waits a moment and asks again: it never sees an
-- entry half moved.
--
-- What the pool has at addresses of the entry is given as the number of
-- those addresses that the pool touches, and for each the address, what
-- the entry keeps for it (its path, below, and its balance in the chain if
-- it has one), the number of its postings and the postings
-- (Haskoin.Store.Fleet.Pool.Layout).
--
-- 'bals', 'page': then '1' to note that the key was used or '' not to,
-- the initial gap and the gap. The numbers of addresses are not given:
-- the answer has them. Both work out what a scan of the key reads of the
-- entry (below), and answer the numbers of addresses of the entry in each
-- chain, its lookahead included, short '1' if the lookahead of a chain is
-- less than half the gap, and had '1' if an address that the scan reads
-- has a transaction. 'page', for a page of the lists of the key, ends
-- there. 'bals' adds, for each address that the scan reads, the address,
-- what the entry keeps for it, the number of its postings in the pool and
-- the postings. A path is five bytes: the chain of the key that the
-- address is in, and its number there.
--
-- 'txs', 'outs': then the two numbers; where to start: 'top' and two
-- ''; 'score' with a score and ''; or 'at' with a score and the bytes that
-- the members of that score are to be no smaller than; 'first' or
-- 'again'; how many of the list of the chain to skip and to give, 0 for
-- all; and, for 'outs' asked again, the outputs of the chain that the pool
-- spends. 'first' answers what the pool has at addresses of the entry,
-- and the list of the chain only if that is nothing: the store works out
-- from the postings how much of the page the pool fills and which outputs
-- it spends, and asks 'again', which answers '0' and the list of the
-- chain. The list gives, for 'txs', a transaction and a score for each;
-- for 'outs', an output, a score, what is kept for it and the path of its
-- address, leaving out the outputs that the pool spends, which are not
-- counted among those skipped either.
--
-- 'count': then the two numbers. What the pool has at addresses of the
-- entry, and the number of transactions of the chain.
--
-- 'have': the id. The two numbers of the entry, whatever block the cache is
-- at: {n0, n1}.
--
-- 'tracked': addresses. A string with '1' for each address that an entry
-- has and '0' for the others.
--
-- An entry that a move of the tip is writing in pieces is marked, and a
-- read of it answers 'marked' until the move is committed. A move whose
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
  refused = prefix .. 'fx:refused'
}
local k = pool.keys(prefix)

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

-- everything else is for a store that answers from the fleet tip, and
-- the entry holds the chain at that tip alone
local tip, id = ARGV[4], ARGV[7]
local e = key.entry .. id .. ':'
if fleet ~= tip then
  return {'raced'}
end
local answer, v = pool.pin(k, prefix, tip, ARGV[5], ARGV[6])
if not v then
  return answer
end
local function also(x)
  answer[#answer + 1] = x
  return answer
end
-- a miss of 'bals' or 'page' gives, after 'miss', the bytes at which a
-- build of the key was last refused as too large, if one was
-- (Haskoin.Store.Fleet.XPub.Decide.refuse): a store whose bound is below
-- them refuses the request without asking the indexer
local function miss()
  local refused = (what == 'bals' or what == 'page') and redis.call('HGET', key.refused, id)
  -- HGET gives false for no field, and nil ends the list
  return {answer[1], answer[2], answer[3], 'miss', refused or nil}
end

if (redis.call('GET', key.tip) or '') ~= here then
  return miss()
end
-- an entry that a move of the tip is writing is read when it is done
if redis.call('SISMEMBER', key.marked, id) == 1 then
  if moving() then
    return also('marked')
  end
  return miss()
end
-- every read gives the version of the entry, which each change stamps
also('hit')
also(redis.call('HGET', e .. 'meta', 'ver') or '0')

-- the postings at the version of the addresses of the entry that the
-- pool touches then: a table by the address. The entry keeps its
-- addresses as a set too, so that one intersection with the addresses of
-- the pool finds them, going through the smaller of the two.
local function pooled()
  local hits = {}
  for _, a in ipairs(redis.call('SINTER', e .. 'aset', k.addrs)) do
    local found = pool.postings(k, k.addr, a, v, tsize)
    if #found > 0 then
      hits[a] = found
    end
  end
  return hits
end

-- an address with its postings, after what the entry keeps for it
local function posted(found)
  also(tostring(#found))
  for _, m in ipairs(found) do
    also(m)
  end
end

-- 'bals' and 'page': what a scan of the key reads of the entry, worked
-- out from its addresses as Haskoin.Store.Common.scanXPubBals reads a key;
-- {'miss'} if the scan reads an address that the entry lacks, or if an
-- address that it does not read is used. Otherwise the numbers of
-- addresses in each chain, the lookahead (the addresses after the scan)
-- less than half the gap in a chain ('1' or ''), and an address that the
-- scan reads used ('1' or ''). An address is used if the entry keeps a
-- balance for it, which it does only for a balance that is not null, or
-- if the pool has a transaction at it at the version. That is whether its
-- balance with the pool is null, because a balance that is not null
-- always has a transaction, in the chain and in the pool alike.
if what == 'bals' or what == 'page' then
  local addrs = redis.call('HGETALL', e .. 'addrs')
  if #addrs == 0 then
    return miss()
  end
  if ARGV[8] ~= '' then
    greedy_use(key.prio, key.level, id, redis.call('HGET', e .. 'meta', 'cost'))
  end
  local igap, gap = tonumber(ARGV[9]), tonumber(ARGV[10])
  -- what the pool has at the addresses of the entry: most keys have
  -- nothing, which costs one intersection
  local hits = pooled()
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
      local u = #kept > 5 or hits[addrs[i]] ~= nil
      if m > 1 then
        if u then
          return miss()
        end
      elseif used[m][n] ~= nil then
        return miss()
      else
        used[m][n], held[m] = u, held[m] + 1
      end
    end
  end
  for m = 0, 1 do
    for n = 0, held[m] - 1 do
      if used[m][n] == nil then
        return miss()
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
    return miss()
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
      return miss()
    end
    s = {[0] = math.max(igap, last0 + 1 + gap), [1] = last1 + 1 + gap}
  end
  for m = 0, 1 do
    for n = s[m], held[m] - 1 do
      if used[m][n] then
        return miss()
      end
    end
  end
  local short = held[0] - s[0] < math.floor(gap / 2) or held[1] - s[1] < math.floor(gap / 2)
  for _, x in ipairs({held[0], held[1], short and '1' or '', last0 >= 0 and '1' or ''}) do
    also(tostring(x))
  end
  if what == 'page' then
    return answer
  end
  -- 'bals': each address that the scan gives, with what the entry keeps
  -- for it and its postings in the pool
  for i = 1, #addrs, 2 do
    local a, kept = addrs[i], addrs[i + 1]
    local m, n = 2, 0
    if #kept >= 5 then
      m, n = place(kept)
    end
    if m <= 1 and n < s[m] then
      also(a)
      also(kept)
      posted(hits[a] or {})
    end
  end
  return answer
end

-- an entry with other numbers of addresses than the request read first
-- was built since: the request is answered again, from the cache, rather
-- than from the indexer
local n0, n1 = numbers(e)
if n0 + n1 == 0 then
  return miss()
elseif n0 ~= tonumber(ARGV[8]) or n1 ~= tonumber(ARGV[9]) then
  return {answer[1], answer[2], answer[3], 'moved'}
end

-- what the pool has at the addresses of the entry, each with what the
-- entry keeps for it; the postings, by the address
local function touched()
  local hits = pooled()
  local list = {}
  for a, _ in pairs(hits) do
    list[#list + 1] = a
  end
  table.sort(list, before)
  also(tostring(#list))
  for _, a in ipairs(list) do
    also(a)
    also(redis.call('HGET', e .. 'addrs', a))
    posted(hits[a])
  end
  return hits
end

if what == 'count' then
  touched()
  return also(tostring(redis.call('ZCARD', e .. 'txs')))
end

-- 'txs' and 'outs': first what the pool has, and the list of the chain
-- only if the pool touches no address of the entry; then, asked again,
-- the list of the chain alone
local zkey = e .. what
local mode, score, bytes = ARGV[10], ARGV[11], ARGV[12]
local skip, many = tonumber(ARGV[14]), tonumber(ARGV[15])
if ARGV[13] == 'first' then
  local hits = touched()
  if next(hits) ~= nil then
    return answer
  end
else
  also('0')
end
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
-- the outputs of the chain that the pool spends, which the store found in
-- the postings: left out of the list, and not counted among those skipped
local spent, ranks = {}, {}
if what == 'outs' then
  for i = 16, #ARGV do
    spent[ARGV[i]] = true
    local r = redis.call('ZRANK', zkey, ARGV[i])
    if r then
      ranks[#ranks + 1] = r
    end
  end
  table.sort(ranks)
end
-- past so many that are listed: each spent one before the place where
-- the page starts moves it one further
local base = first
first = first + skip
for _, r in ipairs(ranks) do
  if r >= base and r < first then
    first = first + 1
  end
end

local last = -1
if many > 0 then
  last = first + many + #ranks - 1
end
local rows = redis.call('ZRANGE', zkey, first, last, 'WITHSCORES')
local found = 0
for j = 1, #rows, 2 do
  local o = rows[j]
  if not spent[o] and (many == 0 or found < many) then
    found = found + 1
    answer[#answer + 1] = o
    answer[#answer + 1] = rows[j + 1]
    if what == 'outs' then
      local kept = redis.call('HGET', e .. 'oval', o)
      answer[#answer + 1] = kept
      -- what is kept: an amount, a space, the length of the address, a
      -- space, the address and the script
      local length, rest = string.match(kept or '', '^%d+ (%d+) (.*)$')
      local at = rest and redis.call('HGET', e .. 'addrs', string.sub(rest, 1, tonumber(length)))
      answer[#answer + 1] = string.sub(at or '', 1, 5)
    end
  end
end
return answer
