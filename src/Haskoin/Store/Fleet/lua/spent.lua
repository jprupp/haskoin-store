-- What the keeper asks before it writes a batch of the pool, in one call:
-- for each output, or each transaction, that ARGV[2] and after name, the
-- number of the members of pool:spent that start with it, then those
-- members, whatever the lives of their spenders. ARGV[1] is the prefix of
-- the keys. Haskoin.Store.Fleet.Pool.Write calls it, after pool.lua; one
-- command for each would cost the keeper more than Redis.
local k = pool.keys(ARGV[1])
local answer = {}
for i = 2, #ARGV do
  local rows = redis.call('ZRANGEBYLEX', k.spent, '[' .. ARGV[i], pool.upto(ARGV[i]))
  answer[#answer + 1] = tostring(#rows)
  for _, m in ipairs(rows) do
    answer[#answer + 1] = m
  end
end
return answer
