-- GreedyDual for the caches of xpubs in Redis: greedyLua in Haskoin.Store.XPub,
-- put before the scripts that use it. A use: priority = level + cost.
local function greedy_use(prio, level, id, cost)
  local p = tonumber(redis.call('GET', level) or '0') + (tonumber(cost) or 0)
  redis.call('ZADD', prio, p, id)
end
