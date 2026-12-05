-- Decisions made in Haskell, carried out in one step: atomicScript in
-- Haskoin.Store.Fleet.Atomic.Redis, for Haskoin.Store.Fleet.Atomic, which
-- says why. This script decides nothing. It asks Redis questions, and it
-- carries out a list of writes if the answers to questions are what the
-- caller was told before.
--
-- ARGV[1] is what to do. Everything else comes as lists, a thousand
-- items to an argument, each argument one string in MessagePack: Redis
-- closes the connection of a command with more than 1,048,576 arguments,
-- and the move of the tip over one block has that many words. An argument
-- is unpacked when its turn comes and let go after it, so that the script
-- never holds more than a thousand items unpacked.
--
-- 'read': lists of questions. Returns the clock of Redis in milliseconds,
-- as a string, and then the answer to each question.
--
-- 'apply': the number of lists of questions, those lists, and lists of
-- writes. A question comes after the answer that the caller has for it.
-- Returns {'raced', n} if the answer to question n, from 1, is another
-- now, and has changed nothing then; {'done'} once it has carried out
-- every write.
--
-- A question is a letter for the shape of its answer, and the words of its
-- command: 'p' for an answer to take as it is, 'u' for a list in no order,
-- as the members of a set, 'h' for the fields of a hash with their values,
-- and 'k' for the fields of a hash whose value is a number above a bound,
-- which is then the first of the words, before the command.
--
-- An answer is given as a string that says all of it, so that two answers
-- are the same when their strings are: 'n' for none, 'i' a number and ';',
-- 's' a length, ':' and so many bytes, 'a' a count, ';' and so many
-- answers. A list in no order is given in the order of the SHA-1 of its
-- members, and a hash as pairs in the order of the SHA-1 of its fields:
-- that order is the same every time, which the order of the bytes is not
-- where Redis compares strings as some language does.
--
-- A write is the words of one command, the same with two words in front
-- of it, or two words, '!WIPE' and an index.
--
-- The index of an area. A decision that empties the pool or the cache of
-- extended public keys has to delete keys that it does not know, one for
-- each address, transaction or entry, and KEYS would walk every key of the
-- server for them, with every client of that Redis waiting: the server may
-- be one that other programs use. So each area has an index, a set in a
-- key of its own that no key of the model of Redis has, of the names of
-- the keys of the area that exist. A command to a key of an area comes
-- with '!ADD' and the index in front, if it can make the key, and with
-- '!KEEP' and the index if it can take it out of Redis. After an '!ADD'
-- the key is put in the index (SADD, which does nothing if it is there).
-- After a '!KEEP' it is taken out of the index if it is no longer there
-- (EXISTS). So the index is the keys of the area that exist, and does not
-- grow with those that are gone. '!WIPE' and an index deletes the keys in
-- the index, a thousand at a time, and the index.
--
-- This decides nothing: which of the two is said by the caller, for each
-- kind of write, and the script only does what it is told, after the
-- command, to the key that the command names (its second word). It is safe
-- in a script because Redis runs a script alone: no other client sees a
-- key without its place in the index, nor the reverse; and it is the same
-- every time: the keys and the index after a call are a function of the
-- writes and of what was there, whatever the order of SSCAN.
--
-- Costs, in calls to Redis: a command to a key of an area costs one more
-- (SADD) or, to take out, one more (EXISTS) and, if the key is gone, one
-- more (SREM). A wipe costs one SSCAN and one DEL for each thousand keys
-- of the area, and one DEL of the index: it depends on the keys of the
-- area, and on nothing else in Redis.
--
-- No write comes before the last answer is compared, and nothing is
-- decided between two writes: each is a plain command to a key of the kind
-- that the command is for. So a call changes everything it was given or
-- nothing, which a script that reads and writes in turn cannot promise:
-- Redis keeps what a script wrote before it failed.
local mode = ARGV[1]

local function enc(r)
  local t = type(r)
  if t == 'string' then
    return 's' .. #r .. ':' .. r
  elseif t == 'number' then
    return 'i' .. string.format('%.0f', r) .. ';'
  elseif t == 'table' then
    if r.ok then
      return 's' .. #r.ok .. ':' .. r.ok
    end
    local parts = {'a' .. #r .. ';'}
    for i = 1, #r do
      parts[#parts + 1] = enc(r[i])
    end
    return table.concat(parts)
  end
  return 'n'
end

-- pairs of a key to order by and an item, as the items in the order of
-- the SHA-1 of their keys
local function ordered(keyed)
  for _, pair in ipairs(keyed) do
    pair[1] = redis.sha1hex(pair[1])
  end
  table.sort(keyed, function(a, b) return a[1] < b[1] end)
  local out = {}
  for i, pair in ipairs(keyed) do
    out[i] = pair[2]
  end
  return out
end

-- the answer to a question: its words, from a place in a list
local function ask(q, from)
  local shape = q[from]
  local words = {}
  for i = from + 1, #q do
    words[#words + 1] = q[i]
  end
  local above
  if shape == 'k' then
    above = tonumber(table.remove(words, 1))
  end
  local r = redis.call(unpack(words))
  if shape == 'k' then
    -- of a hash, the fields whose value is a number above the bound
    local keyed = {}
    for i = 1, #r, 2 do
      local n = tonumber(r[i + 1])
      if n and n > above then
        keyed[#keyed + 1] = {r[i], r[i]}
      end
    end
    r = ordered(keyed)
  elseif shape == 'u' then
    local keyed = {}
    for i, member in ipairs(r) do
      keyed[i] = {member, member}
    end
    r = ordered(keyed)
  elseif shape == 'h' then
    local keyed = {}
    for i = 1, #r, 2 do
      keyed[#keyed + 1] = {r[i], {r[i], r[i + 1]}}
    end
    r = ordered(keyed)
  end
  return enc(r)
end

if mode == 'read' then
  local time = redis.call('TIME')
  local answers = {string.format('%.0f', time[1] * 1000 + math.floor(time[2] / 1000))}
  for a = 2, #ARGV do
    for _, q in ipairs(cmsgpack.unpack(ARGV[a])) do
      answers[#answers + 1] = ask(q, 1)
    end
  end
  return answers
end

-- apply: compare every answer, and only then write
local asked = tonumber(ARGV[2])
local n = 0
for a = 3, 2 + asked do
  for _, q in ipairs(cmsgpack.unpack(ARGV[a])) do
    n = n + 1
    if ask(q, 2) ~= q[1] then
      return {'raced', tostring(n)}
    end
  end
end
-- delete keys, a thousand to a call: DEL takes as many as it is given, and
-- a Lua function can unpack only so many
local function delete(keys)
  for from = 1, #keys, 1000 do
    redis.call('DEL', unpack(keys, from, math.min(from + 999, #keys)))
  end
end

for a = 3 + asked, #ARGV do
  for _, words in ipairs(cmsgpack.unpack(ARGV[a])) do
    local tag = words[1]
    if tag == '!WIPE' then
      local index = words[2]
      -- the keys of the index are not deleted while it is read: the cursor
      -- of SSCAN stays good
      local cursor = '0'
      repeat
        local r = redis.call('SSCAN', index, cursor, 'COUNT', 1000)
        cursor = r[1]
        delete(r[2])
      until cursor == '0'
      redis.call('DEL', index)
    elseif tag == '!ADD' or tag == '!KEEP' then
      local index = words[2]
      local command = {unpack(words, 3)}
      local key = command[2]
      redis.call(unpack(command))
      if tag == '!ADD' then
        redis.call('SADD', index, key)
      elseif redis.call('EXISTS', key) == 0 then
        redis.call('SREM', index, key)
      end
    else
      redis.call(unpack(words))
    end
  end
end
return {'done'}
