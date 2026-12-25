-- The tree of an xpub in the cache (Haskoin.Store.XPub.Tree), after
-- pool.lua.
--
-- The tree of a key is one hash, <prefix>xt<format>:<id>. Its fields:
--
-- * 'a0' and 'a1': the addresses of the external and the change chain, in
--   the order of their indices, each of the width that the root gives. A
--   field is only ever appended to, and a reader takes it up to the cut of
--   its root.
-- * 'n' and 16 bytes: a page, a node or a root, named by the first 16
--   bytes of the SHA-256 of its bytes, written once. A page starts with
--   'p', a node with 'n', a root with 'r'.
-- * 32 bytes, the hash of a block: the name of the root at that block.
-- * 'o': the blocks whose roots the hash keeps, by height, lowest first,
--   36 bytes each: the height (4 bytes, big-endian) and the hash.
--
-- The bytes. A summary is 44 bytes: the sums of confirmed balance, coins,
-- transactions and received (8 bytes each), the last used index plus one
-- (4 bytes, 0 for none) and the newest number plus one (8 bytes, 0 for
-- none). A child is a name and a summary: 60 bytes. A node is 'n', the
-- count of its children (1 byte) and the children. A page is 'p', the
-- count of its addresses (1 byte), the newest number plus one of each (8
-- bytes each), then what only the store reads. A root is 'r', the width of
-- an address (1 byte), then for each chain its cut (4 bytes) and a child
-- (zeros if the cut is 0), then 0 if its ranges are not built, or 1, the
-- count of their groups (4 bytes) and each group's name, four counts and
-- what it moves (40 bytes). A group of ranges is a field named as a page
-- is, starting with 'g', which only the store reads.
--
-- The shape follows from the cut: a chain of P pages has L levels of
-- nodes, the least L with 64^L >= P, so a child of a node of level L
-- holds 64^L addresses, and a top of level 0 is a page.
--
-- Every number that the script reads is below 2^53 and exact in Lua.

local cmd = ARGV[1]

local function u32(s, at)
  local a, b, c, d = string.byte(s, at, at + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function u64(s, at)
  local a, b, c, d, e, f, g, h = string.byte(s, at, at + 7)
  return ((((((a * 256 + b) * 256 + c) * 256 + d) * 256 + e) * 256 + f) * 256 + g) * 256 + h
end

-- the levels of nodes above the pages of a chain of a cut
local function levels(cut)
  local pages = math.floor((cut + 63) / 64)
  local l, cap = 0, 1
  while cap < pages do
    cap = cap * 64
    l = l + 1
  end
  return l
end

-- the tops of a root: chain, cut, name, newest plus one, level
local function tops(root)
  local found = {}
  for c = 0, 1 do
    local at = 3 + c * 64
    local cut = u32(root, at)
    if cut > 0 then
      found[#found + 1] = {
        chain = c,
        cut = cut,
        name = string.sub(root, at + 4, at + 19),
        newest = u64(root, at + 56),
        coins = u64(root, at + 28),
        level = levels(cut),
        first = 0,
      }
    end
  end
  return found
end

-- the groups of ranges of a root, as tops of level 0 that no descent
-- reads: their names, for the walks of the nodes
local function groups(root)
  local found = {}
  if #root > 130 and string.byte(root, 131) == 1 then
    for g = 0, u32(root, 132) - 1 do
      found[#found + 1] = {name = string.sub(root, 136 + g * 40, 151 + g * 40), level = 0}
    end
  end
  return found
end

-- the tops of a root and its groups of ranges
local function reached(root)
  local found = tops(root)
  for _, g in ipairs(groups(root)) do
    found[#found + 1] = g
  end
  return found
end

-- the children of a node at a level and a first index
local function children(node, level, chain, first)
  local found = {}
  local span = 64 ^ level
  for j = 0, string.byte(node, 2) - 1 do
    local at = 3 + j * 60
    found[#found + 1] = {
      chain = chain,
      name = string.sub(node, at, at + 15),
      newest = u64(node, at + 52),
      coins = u64(node, at + 24),
      level = level - 1,
      first = first + j * span,
    }
  end
  return found
end

-- the blocks of 'o', each {height, hash, the 36 bytes}
local function blocks(order)
  local found = {}
  for at = 1, #order - 35, 36 do
    found[#found + 1] = {u32(order, at), string.sub(order, at + 4, at + 35), string.sub(order, at, at + 35)}
  end
  return found
end

-- A page as an answer gives it, appended to a list: its chain, first index,
-- bytes and addresses, four strings. The address lists read so far are
-- kept in addrs. False if a field is missing.
local function take(key, width, addrs, pages, f, bytes)
  local count = string.byte(bytes, 2)
  local field = 'a' .. f.chain
  if not addrs[field] then
    addrs[field] = redis.call('HGET', key, field) or ''
  end
  local list = string.sub(addrs[field], f.first * width + 1, (f.first + count) * width)
  if #list ~= count * width then
    return false
  end
  pages[#pages + 1] = tostring(f.chain)
  pages[#pages + 1] = tostring(f.first)
  pages[#pages + 1] = bytes
  pages[#pages + 1] = list
  return true
end

-- A binary heap in a list, the first by 'first' at its head.
local function push(heap, x, first)
  local i = #heap + 1
  heap[i] = x
  while i > 1 do
    local up = math.floor(i / 2)
    if not first(heap[i], heap[up]) then
      break
    end
    heap[i], heap[up] = heap[up], heap[i]
    i = up
  end
end

local function pop(heap, first)
  local top, n = heap[1], #heap
  heap[1] = heap[n]
  heap[n] = nil
  n = n - 1
  local i = 1
  while true do
    local l, r, m = 2 * i, 2 * i + 1, i
    if l <= n and first(heap[l], heap[m]) then
      m = l
    end
    if r <= n and first(heap[r], heap[m]) then
      m = r
    end
    if m == i then
      break
    end
    heap[i], heap[m] = heap[m], heap[i]
    i = m
  end
  return top
end

-- the order of the descent: the greatest newest number first, then
-- external before change, then a lower index
local function sooner(a, b)
  if a.newest ~= b.newest then
    return a.newest > b.newest
  end
  if a.chain ~= b.chain then
    return a.chain < b.chain
  end
  return a.first < b.first
end

-- the same for numbers, the greatest at the head, with the comparisons
-- written out: a descent pushes and pops one for each address it takes
local function pushNumber(heap, x)
  local i = #heap + 1
  while i > 1 do
    local up = math.floor(i / 2)
    if heap[up] >= x then
      break
    end
    heap[i] = heap[up]
    i = up
  end
  heap[i] = x
end

local function popNumber(heap)
  local top, n = heap[1], #heap
  local x = heap[n]
  heap[n] = nil
  n = n - 1
  if n == 0 then
    return top
  end
  local i = 1
  while true do
    local m = 2 * i
    if m > n then
      break
    end
    if m < n and heap[m + 1] > heap[m] then
      m = m + 1
    end
    if x >= heap[m] then
      break
    end
    heap[i] = heap[m]
    i = m
  end
  heap[i] = x
  return top
end

-- The newest pages of a tree: down from the tops by the newest number,
-- the greatest first (on a tie, external before change, a lower index
-- first), until the pages taken hold p addresses with a number above the
-- newest number left out, or nothing with a transaction is left out.
-- From a start (top: the start plus one, math.huge for none): every page
-- with a number above the start is taken, and only the addresses whose
-- newest number is at or below the start count towards p. Below a bound
-- of an earlier read (below: the bound plus one, math.huge for none), a
-- page with a greater number is passed over unread: that read gave it.
-- Each page with its chain, first index, bytes and addresses; and the
-- bound, the newest plus one left out (0 for none), as 8 bytes. False if
-- a field is missing. The frontier and the numbers of the pages taken are
-- heaps, so that a descent costs in proportion to what it reads.
local function newest(key, root, p, top, below)
  local width = string.byte(root, 2)
  local frontier = {}
  for _, t in ipairs(tops(root)) do
    if t.newest > 0 then
      push(frontier, t, sooner)
    end
  end
  local addrs = {}
  local pages = {}
  local pending = {}
  local counted = 0
  local bound = 0
  while true do
    local f = frontier[1]
    bound = f and f.newest or 0
    while #pending > 0 and pending[1] > bound do
      popNumber(pending)
      counted = counted + 1
    end
    if bound == 0 or (counted >= p and bound <= top) then
      break
    end
    pop(frontier, sooner)
    if f.level > 0 then
      local bytes = redis.call('HGET', key, 'n' .. f.name)
      if not bytes then
        return false
      end
      for _, c in ipairs(children(bytes, f.level, f.chain, f.first)) do
        if c.newest > 0 then
          push(frontier, c, sooner)
        end
      end
    elseif f.newest <= below then
      local bytes = redis.call('HGET', key, 'n' .. f.name)
      if not bytes then
        return false
      end
      for i = 0, string.byte(bytes, 2) - 1 do
        -- a number above the start never counts
        local n = u64(bytes, 3 + i * 8)
        if n > 0 and n <= top then
          pushNumber(pending, n)
        end
      end
      if not take(key, width, addrs, pages, f, bytes) then
        return false
      end
    end
  end
  local b = ''
  for _ = 1, 8 do
    b = string.char(bound % 256) .. b
    bound = math.floor(bound / 256)
  end
  return {pages, b}
end

-- Every page of a tree, or (funded) every page below a child whose sum of
-- coins is not zero, external chain first, by index; as 'newest' gives
-- them, with a bound of 0. False if a field is missing.
local function every(key, root, funded)
  local width = string.byte(root, 2)
  local addrs = {}
  local pages = {}
  local function down(f)
    if funded and f.coins == 0 then
      return true
    end
    local bytes = redis.call('HGET', key, 'n' .. f.name)
    if not bytes then
      return false
    end
    if f.level == 0 then
      return take(key, width, addrs, pages, f, bytes)
    end
    for _, c in ipairs(children(bytes, f.level, f.chain, f.first)) do
      if not down(c) then
        return false
      end
    end
    return true
  end
  for _, t in ipairs(tops(root)) do
    if not down(t) then
      return false
    end
  end
  return {pages, string.rep('\0', 8)}
end

-- 'wallet': the prefix of the hashes, the prefix of the fleet, the state
-- that the request answers from (the block, and the word and the version
-- of the pool, or two '' before its first read of the pool), which pages
-- ('n' the newest, 'c' those with coins, 'a' all), p, the start and the
-- bound of an earlier read ('' for none) of the newest, whether to test
-- the pool ('1' or '0'), how many addresses a call of SMISMEMBER takes,
-- the count of keys, their ids, then the loose addresses of the request.
-- First {'ok', word, version} as pool.pin gives it, or {'ok', '', ''} if
-- the pool is not tested. Then for each key: {'miss', o} if the hash has
-- no tree at the block; or {'hit', o, root, bound, pages, pooled, loose}:
-- pages as above, four strings each; pooled, for each address below a cut
-- that the set of addresses of the pool has, its chain, index and bytes;
-- loose, for each loose address that is one of the key's below a cut, its
-- place among the loose ones (from 0), chain and index.
--
-- The set has no versions. It holds every address with a posting at the
-- version of the request only while the clean-up has not passed that
-- version, so the test of the pool is a read at a state like those of
-- read.lua: {{'raced'}} or {{'gone'}} is the whole answer if the state
-- cannot be read.
if cmd == 'wallet' then
  local base, prefix, block, mode = ARGV[2], ARGV[3], ARGV[4], ARGV[7]
  local p, top = tonumber(ARGV[8]), ARGV[9] == '' and math.huge or tonumber(ARGV[9]) + 1
  local below = ARGV[10] == '' and math.huge or tonumber(ARGV[10]) + 1
  local touch, chunk, count = ARGV[11] == '1', tonumber(ARGV[12]), tonumber(ARGV[13])
  local names = pool.keys(prefix)
  local answer = {{'ok', '', ''}}
  if touch then
    local state, v = pool.pin(names, prefix, block, ARGV[5], ARGV[6])
    answer[1] = state
    if not v then
      return answer
    end
  end
  local loose = {}
  for i = 14 + count, #ARGV do
    loose[ARGV[i]] = i - 14 - count
  end
  for k = 1, count do
    local key = base .. ARGV[13 + k]
    local got = redis.call('HMGET', key, block, 'o')
    local order = got[2] or ''
    local root = got[1] and redis.call('HGET', key, 'n' .. got[1])
    local found = root
      and (mode == 'n' and newest(key, root, p, top, below) or (mode ~= 'n' and every(key, root, mode == 'c')))
    if not found then
      answer[k + 1] = {'miss', order}
    else
      local width = string.byte(root, 2)
      local pooled, mine = {}, {}
      if touch then
        for _, t in ipairs(tops(root)) do
          local list = string.sub(redis.call('HGET', key, 'a' .. t.chain) or '', 1, t.cut * width)
          local asked = {}
          for i = 0, t.cut - 1 do
            local a = string.sub(list, i * width + 1, (i + 1) * width)
            asked[#asked + 1] = a
            if loose[a] then
              mine[#mine + 1] = tostring(loose[a])
              mine[#mine + 1] = tostring(t.chain)
              mine[#mine + 1] = tostring(i)
            end
          end
          for from = 1, #asked, chunk do
            local upto = math.min(from + chunk - 1, #asked)
            local members = redis.call('SMISMEMBER', names.addrs, unpack(asked, from, upto))
            for j, m in ipairs(members) do
              if m == 1 then
                pooled[#pooled + 1] = tostring(t.chain)
                pooled[#pooled + 1] = tostring(from + j - 2)
                pooled[#pooled + 1] = asked[from + j - 1]
              end
            end
          end
        end
      end
      answer[k + 1] = {'hit', order, root, found[2], found[1], pooled, mine}
    end
  end
  return answer
end

-- the nodes and pages of a tree: every name below a root, with its level,
-- by the walk of the nodes; false if a node is missing
local function walk(key, root, give)
  local stack = reached(root)
  local names = {}
  while #stack > 0 do
    local f = table.remove(stack)
    names[f.name] = true
    if f.level > 0 then
      local bytes = give(f.name)
      if not bytes then
        return false
      end
      for _, c in ipairs(children(bytes, f.level, f.chain, f.first)) do
        stack[#stack + 1] = c
      end
    end
  end
  return names
end

-- 'nodes': the hash and a block. {'ok', root name, root, then each node's
-- name and bytes}, or {'gone'} if the hash has no tree at the block.
if cmd == 'nodes' then
  local key, block = ARGV[2], ARGV[3]
  local name = redis.call('HGET', key, block)
  local root = name and redis.call('HGET', key, 'n' .. name)
  if not root then
    return {'gone'}
  end
  local answer = {'ok', name, root}
  local ok = walk(key, root, function(n)
    local bytes = redis.call('HGET', key, 'n' .. n)
    if bytes then
      answer[#answer + 1] = n
      answer[#answer + 1] = bytes
    end
    return bytes
  end)
  if not ok then
    return {'gone'}
  end
  return answer
end

-- 'pages': the hash, a block and names of pages. {'ok', then the bytes of
-- each}, or {'gone'} if the hash has no tree at the block or no such page.
if cmd == 'pages' then
  local key = ARGV[2]
  if redis.call('HEXISTS', key, ARGV[3]) == 0 then
    return {'gone'}
  end
  local answer = {'ok'}
  for i = 4, #ARGV do
    local bytes = redis.call('HGET', key, 'n' .. ARGV[i])
    if not bytes then
      return {'gone'}
    end
    answer[#answer + 1] = bytes
  end
  return answer
end

-- 'ranges': the hash, a block, the name of its root without ranges, the
-- name and bytes of the root with them, then names and bytes of their
-- groups. {1} if the hash had the root without at the block: the root with
-- them takes its place; {0} and nothing written if not.
if cmd == 'ranges' then
  local key, block, old, name = ARGV[2], ARGV[3], ARGV[4], ARGV[5]
  if redis.call('HGET', key, block) ~= old then
    return {0}
  end
  for i = 7, #ARGV - 1, 2 do
    redis.call('HSETNX', key, 'n' .. ARGV[i], ARGV[i + 1])
  end
  redis.call('HSETNX', key, 'n' .. name, ARGV[6])
  redis.call('HSET', key, block, name)
  return {1}
end

-- 'put': the hash, how many versions to keep, the seconds of the expiry,
-- the height and hash of the block (36 bytes), the name of the root, the
-- index from which the addresses of each chain are given and those bytes
-- (two pairs), then names and bytes of pages and nodes, the root among
-- them unless the hash has it. {1} if the hash has the tree at the block
-- now, or the block is below every kept one; {0, o} if a page or node
-- that the root needs is in neither the put nor the hash, or an address
-- list would not reach its cut: nothing is written then.
if cmd == 'put' then
  local key, keep, ttl, at, rootName = ARGV[2], tonumber(ARGV[3]), tonumber(ARGV[4]), ARGV[5], ARGV[6]
  local height, block = u32(at, 1), string.sub(at, 5)
  local order = redis.call('HGET', key, 'o') or ''
  local kept = blocks(order)
  if #kept >= keep then
    local below = true
    for _, b in ipairs(kept) do
      if height >= b[1] then
        below = false
      end
    end
    if below then
      return {1}
    end
  end
  if redis.call('HEXISTS', key, block) == 1 then
    redis.call('EXPIRE', key, ttl)
    return {1}
  end
  local given = {}
  for i = 11, #ARGV - 1, 2 do
    given[ARGV[i]] = ARGV[i + 1]
  end
  local root = given[rootName] or redis.call('HGET', key, 'n' .. rootName)
  if not root then
    return {0, order}
  end
  -- what of the put the root reaches: a name that the hash has is there
  -- with all below it, since a put writes a node only when all below it is
  -- there, and no reachable name is deleted
  local write = {}
  local stack = reached(root)
  while #stack > 0 do
    local f = table.remove(stack)
    local bytes = given[f.name]
    if bytes then
      write[f.name] = bytes
      if f.level > 0 then
        for _, c in ipairs(children(bytes, f.level, f.chain, f.first)) do
          stack[#stack + 1] = c
        end
      end
    elseif redis.call('HEXISTS', key, 'n' .. f.name) == 0 then
      return {0, order}
    end
  end
  local width = string.byte(root, 2)
  local lists = {}
  for c = 0, 1 do
    local field, start, bytes = 'a' .. c, tonumber(ARGV[7 + 2 * c]) * width, ARGV[8 + 2 * c]
    local cut = u32(root, 3 + c * 64) * width
    local have = redis.call('HGET', key, field) or ''
    if #have < cut then
      if #have < start or start + #bytes < cut then
        return {0, order}
      end
      lists[field] = have .. string.sub(bytes, #have - start + 1)
    end
  end
  for field, list in pairs(lists) do
    redis.call('HSET', key, field, list)
  end
  for name, bytes in pairs(write) do
    redis.call('HSETNX', key, 'n' .. name, bytes)
  end
  redis.call('HSETNX', key, 'n' .. rootName, root)
  redis.call('HSET', key, block, rootName)
  -- the kept blocks, the new one with them, by height; the lowest go
  kept[#kept + 1] = {height, block, at}
  table.sort(kept, function(x, y)
    if x[1] ~= y[1] then
      return x[1] < y[1]
    end
    -- of two at one height, the new one is kept
    return x[3] ~= at and y[3] == at
  end)
  local dropped = {}
  while #kept > keep do
    local b = table.remove(kept, 1)
    dropped[#dropped + 1] = redis.call('HGET', key, b[2])
    redis.call('HDEL', key, b[2])
  end
  local list = ''
  local roots = {}
  for _, b in ipairs(kept) do
    list = list .. b[3]
    roots[redis.call('HGET', key, b[2])] = true
  end
  redis.call('HSET', key, 'o', list)
  local sweep = false
  for _, d in ipairs(dropped) do
    if d and not roots[d] then
      sweep = true
    end
  end
  if sweep then
    local reached = {}
    for r in pairs(roots) do
      reached[r] = true
      local names = walk(key, redis.call('HGET', key, 'n' .. r), function(n)
        return redis.call('HGET', key, 'n' .. n)
      end)
      for n in pairs(names or {}) do
        reached[n] = true
      end
    end
    for _, f in ipairs(redis.call('HKEYS', key)) do
      if #f == 17 and string.sub(f, 1, 1) == 'n' and not reached[string.sub(f, 2)] then
        redis.call('HDEL', key, f)
      end
    end
  end
  redis.call('EXPIRE', key, ttl)
  return {1}
end

return redis.error_reply('tree.lua: unknown command')
